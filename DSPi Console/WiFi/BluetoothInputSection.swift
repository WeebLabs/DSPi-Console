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

    /// Radio builds with the Bluetooth sink list RADIO.BT_CONFIG.
    static func isSupported(_ vm: DSPViewModel) -> Bool {
        vm.isDeviceConnected && vm.transport.implements(VC.RADIO.BT_CONFIG, set: false) == true
    }

    /// "No phones paired", "1 phone paired", "3 phones paired".
    static func pairedText(_ bonds: Int) -> String {
        switch bonds {
        case 0: return "No phones paired"
        case 1: return "1 phone paired"
        default: return "\(bonds) phones paired"
        }
    }

    static func canForgetPairings(bonds: Int, locked: Bool) -> Bool { bonds > 0 && !locked }

    /// Edits are kept only while the device still holds the value they started from.
    @State private var edits: (base: WirelessSwitches.Bluetooth, value: WirelessSwitches.Bluetooth)?
    @State private var applyStatus: (message: String, isError: Bool)?

    private var locked: Bool { readOnly || adoption.isWorking || switches.busy || adoption.pendingReset != nil }

    private var draft: WirelessSwitches.Bluetooth {
        guard let stored = switches.bluetooth else { return WirelessSwitches.Bluetooth() }
        if let edits, edits.base == stored { return edits.value }
        return stored
    }

    private func binding(_ key: WritableKeyPath<WirelessSwitches.Bluetooth, Bool>) -> Binding<Bool> {
        Binding(get: { draft[keyPath: key] }, set: { on in
            guard let stored = switches.bluetooth else { return }
            var value = draft
            value[keyPath: key] = on
            edits = value == stored ? nil : (stored, value)
            applyStatus = nil
        })
    }

    var body: some View {
        let stored = switches.bluetooth
        let live = switches.bluetoothLive
        let dirty = stored != nil && draft != stored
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
                        Text("Lets phones play audio to the device over Bluetooth.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .toggleStyle(.switch)
            .padding(.vertical, 4)
            .disabled(locked || stored == nil)
            .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")

            if stored?.sink == true { statusRow(live) }

            if draft.sink {
                Toggle(isOn: binding(\.discoverable)) {
                    RadioRows.settingLabel(title: "Discoverable", icon: "eye") {
                        RadioRows.detailText("Phones nearby can find the device to pair.")
                    }
                }
                .toggleStyle(.switch)
                .disabled(locked)
                .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")

                Toggle(isOn: binding(\.connectable)) {
                    RadioRows.settingLabel(title: "Connectable", icon: "link") {
                        RadioRows.detailText("Paired phones can connect.")
                    }
                }
                .toggleStyle(.switch)
                .disabled(locked)
                .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")
            }

            // Pairings outlive the sink switch, so the row stays while any are stored.
            if draft.sink || live.bonds > 0 {
                RadioRows.settingRow(title: "Paired Phones", icon: "iphone") {
                    RadioRows.detailText(Self.pairedText(live.bonds) + (live.phoneConnected ? ", one connected now" : ""))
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
                RadioRows.statusLine("Pairings forgotten. Forget the device on each phone before pairing it again.",
                                     isError: false)
            }

            applyRow(dirty: dirty)
        } header: {
            Label("Bluetooth Input", systemImage: "dot.radiowaves.left.and.right")
        } footer: {
            Text("Phones pair with the device as a Bluetooth speaker. These settings change only over USB.")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    /// Live state from BT_AUDIO_STATUS, laid out as the ADAT and I2S lock rows.
    private func statusRow(_ live: WirelessSwitches.BluetoothLive) -> some View {
        let active = live.on && !live.memoryHeldElsewhere
        let (word, color) = WirelessSettingsView.pill(live: active, configEnabled: true)
        return HStack {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text("Status")
                    .font(.body)
                if live.memoryHeldElsewhere {
                    Text("Inactive while another wireless input is in use.")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }
            Spacer()
            HStack(spacing: 4) {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                Text(word)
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
                edits = nil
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
            .disabled(!dirty || locked)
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
