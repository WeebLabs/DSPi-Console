//
//  DeviceLinkStatus.swift
//  DSPi Console
//
//  What the UI shows about the path to the selected device: USB, this Mac's
//  own Wi-Fi link, or a hub (whose own link may be Wi-Fi).  Views read it and
//  never ask a transport.  Fed on main by the transports (see AppState).
//

import Foundation
import Combine

/// A short-lived message about a change of link, for the status row.
struct LinkChangeNotice: Equatable {
    enum Kind: Equatable { case info, warning }
    var text: String
    var kind: Kind

    static let failedOverToWiFi = LinkChangeNotice(text: "USB disconnected. Continuing over Wi-Fi.", kind: .info)
    static let backOnUSB = LinkChangeNotice(text: "Back on USB.", kind: .info)
}

final class DeviceLinkStatus: ObservableObject {
    /// How the selected device is reached right now; nil when nothing is.
    /// For a device behind another hub this is that hub's link to it.
    @Published var link: LinkDeviceLink?
    /// True when the device is reached through another Console or a bridge.
    @Published var viaHub = false
    /// Meaningful while `link == .wifi` and the link is this Mac's own.
    @Published var liveness: WiFiLiveness = .idle
    @Published var accessProblem: WiFiAccessProblem?
    /// Cleared by the feeder a few seconds after it is set.
    @Published var notice: LinkChangeNotice?
    /// Address the Wi-Fi link uses, for the tooltip only.
    @Published var wifiHost: String?
    /// Another controller holds a device this Mac wanted over Wi-Fi.  Shown
    /// whatever is selected, until a person picks a device or takes control.
    @Published var conflict: WiFiControlConflict?
    /// Take Control of the conflict's device; set by AppState.
    var takeControl: ((String) -> Void)?

    static let wiredOnlyHelp = "Available over USB only."
    static let wiredOnlySectionCaption = "Connect over USB to change these settings."
    static let firmwareOverWiFiHelp = "Connect the device over USB to install firmware."

    /// Whether `command` can be sent now.  Over Wi-Fi the firmware refuses
    /// wired-only and USB-only commands, so the UI disables them up front.
    func isAvailable(_ command: VendorCommand, set: Bool) -> Bool {
        link != .wifi || !WiFiWire.isRefusedOverWiFi(command, isSet: set)
    }

    var isWiredOnlyUnavailable: Bool { link == .wifi }

    /// Firmware installs need USB: locally, or through a hub whose own link is USB.
    var firmwareInstallAvailable: Bool { link != .wifi }
}
