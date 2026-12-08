//
//  BluetoothInputSection.swift
//  DSPi Console
//
//  Settings > Inputs: the Bluetooth input on radio builds.  It shares its
//  models with Settings > Wireless (AppState); shape in
//  Documentation/wifi_device_ux_shape.md.
//

import SwiftUI
import AppKit

struct BluetoothInputSection: View {
    @ObservedObject var adoption: WiFiAdoption
    @ObservedObject var switches: WirelessSwitches
    /// True when the device is not on local USB: values show, every write is disabled.
    var readOnly: Bool
    /// Bluetooth is the selected input source, so the firmware refuses turning it off.
    var isInputSource = false

    /// Radio builds with the Bluetooth sink list RADIO.BT_CONFIG.
    static func isSupported(_ vm: DSPViewModel) -> Bool {
        vm.isDeviceConnected && vm.transport.implements(VC.RADIO.BT_CONFIG, set: false) == true
    }

    /// "No devices paired", "1 device paired", "3 devices paired".
    static func pairedText(_ bonds: Int) -> String {
        switch bonds {
        case 0: return "No devices paired"
        case 1: return "1 device paired"
        default: return "\(bonds) devices paired"
        }
    }

    static func canForgetPairings(bonds: Int, locked: Bool) -> Bool { bonds > 0 && !locked }

    /// Under the switch while it is held on, and the refused-write line for the same case.
    static let autoSwitchDetail = "Keeps Bluetooth reachable while another input is selected, switches to Bluetooth when a device starts playing, and returns to the previous input when it disconnects. Off, Bluetooth is reachable only while it is the selected input."

    static let inputSourceHoldsMessage = "Bluetooth is the input source. Choose another source before turning this input off."

    @State private var applyStatus: (message: String, isError: Bool)?

    private var locked: Bool { readOnly || adoption.isWorking || switches.busy || adoption.pendingReset != nil }

    private var draft: WirelessSwitches.Bluetooth { switches.bluetoothDraft }

    /// The firmware keeps the sink on while it is the source (RADIO.BT_CONFIG answers VC_ERR_STATE).
    private var sinkHeld: Bool { isInputSource && switches.bluetooth?.sink == true }

    private func binding(_ key: WritableKeyPath<WirelessSwitches.Bluetooth, Bool>) -> Binding<Bool> {
        Binding(get: { draft[keyPath: key] }, set: { on in
            var value = draft
            value[keyPath: key] = on
            switches.editBluetooth(value)
            applyStatus = nil
        })
    }

    var body: some View {
        let stored = switches.bluetooth
        let live = switches.bluetoothLive
        let dirty = switches.bluetoothDirty
        Section {
            if readOnly { WiredOnlyCaption() }

            Toggle(isOn: binding(\.sink)) {
                HStack {
                    Image(systemName: "power")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Enable Bluetooth Input")
                            .font(.body)
                        Text("Lets Bluetooth devices play audio to this DSPi. Turn it on, then choose Bluetooth as the input source.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if sinkHeld {
                            Label(Self.inputSourceHoldsMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundColor(.orange)
                        }
                    }
                }
            }
            .toggleStyle(.switch)
            .padding(.vertical, 4)
            .disabled(locked || stored == nil || (sinkHeld && draft.sink))
            .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : (sinkHeld ? Self.inputSourceHoldsMessage : ""))

            if stored?.sink == true { statusRow(live) }

            if draft.sink {
                Toggle(isOn: binding(\.discoverable)) {
                    RadioRows.settingLabel(title: "Discoverable", icon: "eye") {
                        RadioRows.detailText("Devices nearby can find this DSPi to pair.")
                    }
                }
                .toggleStyle(.switch)
                .disabled(locked)
                .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")

                Toggle(isOn: binding(\.connectable)) {
                    RadioRows.settingLabel(title: "Connectable", icon: "link") {
                        RadioRows.detailText("Paired devices can connect.")
                    }
                }
                .toggleStyle(.switch)
                .disabled(locked)
                .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")

                if switches.autoSwitchSupported {
                    Toggle(isOn: binding(\.autoSwitch)) {
                        RadioRows.settingLabel(title: "Auto Switch", icon: "arrow.triangle.swap") {
                            RadioRows.detailText(Self.autoSwitchDetail)
                        }
                    }
                    .toggleStyle(.switch)
                    .disabled(locked)
                    .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")
                }
            }

            // Pairings outlive the sink switch, so the row stays while any are stored.
            if draft.sink || live.bonds > 0 {
                RadioRows.settingRow(title: "Paired Devices", icon: "iphone") {
                    RadioRows.detailText(Self.pairedText(live.bonds) + (live.deviceConnected ? ", one connected now" : ""))
                } control: {
                    HStack(spacing: 8) {
                        if adoption.state == .forgettingPairings { ProgressView().controlSize(.small) }
                        Button("Forget Bluetooth Pairings...") { forgetPairings() }
                            .disabled(!Self.canForgetPairings(bonds: live.bonds, locked: locked || stored == nil))
                            .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")
                    }
                }
            }
            if let line = WirelessSettingsView.failureLine(adoption, lastAction: .network, ssid: nil,
                                                           readOnly: readOnly, area: .bluetooth) {
                RadioRows.errorRow(line)
            }
            if adoption.lastReset == .bluetoothPairings, case .ready = adoption.state {
                RadioRows.statusLine("Pairings forgotten. On each device, forget this DSPi before pairing it again.",
                                     isError: false)
            }

            applyRow(dirty: dirty)
        } header: {
            Label("Bluetooth Input", systemImage: "dot.radiowaves.left.and.right")
        } footer: {
            Text("Devices pair with this DSPi as a Bluetooth speaker. These settings change only over USB.")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    /// The pill as the ADAT and I2S lock rows show it; while Bluetooth is the source, its playout.
    static func statusPill(_ live: WirelessSwitches.BluetoothLive) -> (word: String, color: Color, detail: String?) {
        if live.isInputSource {
            guard live.playing else { return ("Waiting", .yellow, "Input source, no audio yet") }
            let rate = live.rateHz > 0 ? String(format: ", %.1f kHz", Double(live.rateHz) / 1000) : ""
            return ("Playing", .green, "Input source" + rate)
        }
        let (word, color) = WirelessSettingsView.pill(live: live.on && !live.memoryHeldElsewhere, configEnabled: true)
        return (word, color, nil)
    }

    private func statusRow(_ live: WirelessSwitches.BluetoothLive) -> some View {
        let pill = Self.statusPill(live)
        return HStack {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text("Status")
                    .font(.body)
                if let detail = pill.detail {
                    RadioRows.detailText(detail)
                } else if live.memoryHeldElsewhere {
                    Text("Inactive while the current input source or AirPlay needs its memory. Choosing Bluetooth as the source starts it.")
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            HStack(spacing: 4) {
                Circle()
                    .fill(pill.color)
                    .frame(width: 6, height: 6)
                Text(pill.word)
                    .font(.body)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func applyRow(dirty: Bool) -> some View {
        HStack(spacing: 8) {
            if let applyStatus, !dirty {
                RadioRows.statusLine(applyStatus.message, isError: applyStatus.isError)
            } else if dirty {
                Text("Unapplied changes").font(.caption).foregroundColor(.secondary)
            }
            Spacer(minLength: 8)
            if switches.busy { ProgressView().controlSize(.small) }
            Button("Revert") {
                switches.revertBluetooth()
                applyStatus = nil
            }
            .buttonStyle(.plain)
            .foregroundColor(dirty ? .accentColor : .secondary.opacity(0.5))
            .disabled(!dirty || switches.busy)
            Button("Apply") {
                applyStatus = nil
                switches.setBluetooth(draft) {
                    applyStatus = switches.bluetoothError.map { ($0, true) } ?? ("Saved to the device", false)
                }
            }
            .disabled(!dirty || locked || (sinkHeld && !draft.sink))
            .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")
        }
    }

    /// A modal NSAlert, as the I2S clock mode switch on this page asks.
    private func forgetPairings() {
        adoption.requestReset(.bluetoothPairings)
        guard adoption.pendingReset == .bluetoothPairings else { return }
        let c = WirelessSettingsView.confirmation(.bluetoothPairings)
        let alert = NSAlert()
        alert.messageText = c.title
        alert.informativeText = c.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: c.action).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            adoption.confirmReset()
        } else {
            adoption.cancelReset()
        }
    }
}
