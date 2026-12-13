//
//  WiFiDevicePath.swift
//  DSPi Console
//
//  The contract between the Wi-Fi link to one device and the hub that may
//  attach it.  The UDP engine implements it; the hub's failover logic and its
//  tests program against it.  See Documentation/wifi_device_support_plan.md.
//

import Foundation
import Combine

/// One adopted device reachable over Wi-Fi.  As a HubDevice its `info.link`
/// is `.wifi` and `execute` runs a Link request over UDP (STORE.ALL_PARAMS in
/// chunks, wired-only commands refused locally with VC_ERR_BLOCKED).
protocol WiFiDevicePath: HubDevice {
    /// The USB serial this path was adopted for; the hub keys on it.
    var serial: String { get }
    /// `.wifi`, or `.ble` for the same protocol over the BLE control service.
    var linkKind: LinkDeviceLink { get }

    var liveness: WiFiLiveness { get }
    var livenessPublisher: AnyPublisher<WiFiLiveness, Never> { get }
    /// Set when the device refused this Mac's access; the link is then offline.
    var accessProblem: WiFiAccessProblem? { get }

    /// v2 notification packets from the device, while `wantsNotifications`.
    /// Called on an arbitrary queue.  `origin` is always 0: the hub attributes.
    var onNotification: ((LinkNotification) -> Void)? { get set }
    /// True sends HELLO now and every `WiFiTuning.helloInterval`.
    var wantsNotifications: Bool { get set }

    /// Begin liveness checking (HELLO or a cheap GET) without being attached.
    func start()
    /// Stop all traffic to the device, keepalive included.
    func stop()
    /// Probe now: completion true when the device answered within `timeout`.
    func probe(timeout: TimeInterval, completion: @escaping (Bool) -> Void)

    /// The next connect takes control from whoever holds it (a person pressed Take Control).
    func takeControl()
    /// A person picked the device: clear a displacement so one plain HELLO may go out.
    func prepareToConnect()
    /// Stop, saying BYE first when this Mac holds control; waits up to `wait` for it to leave.
    func release(wait: TimeInterval)
}

extension WiFiDevicePath {
    var linkKind: LinkDeviceLink { .wifi }
    func takeControl() {}
    func prepareToConnect() {}
    func release(wait: TimeInterval) { stop() }
}

/// The order the hub tries a unit's wireless links in.  Today: Wi-Fi while it
/// answers, then Bluetooth, then Wi-Fi that has gone quiet.  This is the one
/// place a rule such as "prefer Bluetooth while it plays Bluetooth audio" belongs.
enum WirelessLinkOrder {
    struct Situation: Equatable {
        /// A Wi-Fi path exists (the unit is adopted, or in open mode).
        var wifi: Bool
        /// The unit answered the latest DISCOVER round.
        var wifiAnswering: Bool
        /// A Bluetooth path exists and the unit is in range.
        var ble: Bool
    }

    static func order(_ s: Situation) -> [LinkDeviceLink] {
        var out: [LinkDeviceLink] = []
        if s.wifi, s.wifiAnswering { out.append(.wifi) }
        if s.ble { out.append(.ble) }
        if s.wifi, !s.wifiAnswering { out.append(.wifi) }
        return out
    }
}
