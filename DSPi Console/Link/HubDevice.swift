//
//  HubDevice.swift
//  DSPi Console
//
//  The hub's view of one attached DSPi: how a command is executed against it
//  and how its identity reads.  A real device is a DeviceTransport (USBDevice);
//  tests inject a fake.  The router talks only to this, so nothing hub-side
//  depends on IOKit.  See networking_plan.md Phase 2.
//

import Foundation

/// Identity the hub publishes for a device (spec 7.4 `device.list`).
struct HubDeviceInfo: Equatable {
    var serial: String
    var platform: UInt8          // 0 RP2040, 1 RP2350, 2 STM32
    var firmware: String         // "1.1.7", without the beta
    /// Beta number, 0 for a final release; nil when the device's platform reply
    /// is shorter than 7 bytes and so cannot say (spec 7.4).
    var firmwareBeta: Int? = nil
    var outputs: Int
    var inputs: Int?
    var wireVersion: Int?
    var link: LinkDeviceLink
    /// The board's own name (SYS.DEVICE_NAME): nil when the firmware cannot
    /// store one, empty when it can but is unnamed (device_name_spec.md 5).
    var boardName: String? = nil
    /// The paged vendor protocol version from SYS.PROTOCOL_INFO; nil for a
    /// legacy (1.1.6 or older) board, which takes no paged command (spec 7.4).
    var protocolVersion: LinkDeviceProtocol? = nil
}

/// How the hub reaches the device; `wifi` is the firmware's UDP control
/// service (Link spec 9.1.2), `ble` the same protocol over its BLE control service.
enum LinkDeviceLink: String, Codable, Equatable {
    case usb, uart, wifi, ble

    /// Reached over a radio, through the firmware's network control rules:
    /// one holder, a token, and wired-only commands refused.
    var isWireless: Bool { self == .wifi || self == .ble }

    /// "Wi-Fi" or "Bluetooth", for messages about a wireless link.
    var displayName: String {
        switch self {
        case .usb: return "USB"
        case .uart: return "UART"
        case .wifi: return "Wi-Fi"
        case .ble: return "Bluetooth"
        }
    }
}

/// One device the hub can drive.  Execution is synchronous and blocking; the
/// router calls it from that device's own serial queue, never the main thread.
protocol HubDevice: AnyObject {
    var info: HubDeviceInfo { get }
    /// Bumps when the underlying connection is replaced, so a result computed
    /// for one attachment is not attributed to the next.
    var generation: UInt64 { get }
    var isConnected: Bool { get }

    /// Run one vendor request and return the Link result.  A SET returns an
    /// empty payload on success; a GET returns the device's bytes.
    func execute(_ request: LinkCmdRequest) -> LinkCmdResponse

    /// A periodic display read whose loss costs nothing.  Over Wi-Fi it is sent
    /// once and dropped on a late reply; every other link runs it as `execute`.
    func executePoll(_ request: LinkCmdRequest) -> LinkCmdResponse
}

extension HubDevice {
    func executePoll(_ request: LinkCmdRequest) -> LinkCmdResponse { execute(request) }
}
