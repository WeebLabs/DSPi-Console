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
    func takeControl() {}
    func prepareToConnect() {}
    func release(wait: TimeInterval) { stop() }
}
