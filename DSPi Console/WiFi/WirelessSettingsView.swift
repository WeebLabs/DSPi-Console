//
//  WirelessSettingsView.swift
//  DSPi Console
//
//  Settings > Wireless: the device's Wi-Fi network, Wi-Fi control and
//  Bluetooth audio.  Shape and copy: Documentation/wifi_device_ux_shape.md.
//

import SwiftUI
import Combine

// MARK: - Radio switches

/// The two stored radio switches adoption does not cover: joining the stored
/// network (RADIO.WIFI_ENABLE) and the Bluetooth sink config (RADIO.BT_CONFIG).
final class WirelessSwitches: ObservableObject {
    struct Bluetooth: Equatable {
        var sink = false
        var discoverable = false
        var connectable = false

        init(raw: UInt8) {
            sink = raw & 0x01 != 0
            discoverable = raw & 0x02 != 0
            connectable = raw & 0x04 != 0
        }

        init() {}

        var raw: UInt8 { (sink ? 1 : 0) | (discoverable ? 2 : 0) | (connectable ? 4 : 0) }
    }

    /// From RADIO.BT_AUDIO_STATUS byte 0 and the bond count at byte 25.
    struct BluetoothLive: Equatable {
        var on = false
        var phoneConnected = false
        var memoryHeldElsewhere = false
        var bonds = 0
    }

    @Published private(set) var bluetooth: Bluetooth?
    @Published private(set) var bluetoothLive = BluetoothLive()
    @Published private(set) var busy = false
    @Published private(set) var lastError: String?

    private let transport: DeviceTransport
    private let canWrite: () -> Bool
    private let queue = DispatchQueue(label: "com.weeblabs.dspi-console.wireless-switches")

    init(transport: DeviceTransport, canWrite: @escaping () -> Bool) {
        self.transport = transport
        self.canWrite = canWrite
    }

    func refresh() {
        queue.async { [self] in
            let config = transport.getData(VC.RADIO.BT_CONFIG, length: 4).flatMap { $0.first }.map(Bluetooth.init(raw:))
            var live = BluetoothLive()
            if let d = transport.getData(VC.RADIO.BT_AUDIO_STATUS, length: 256), d.count > 25 {
                let b = [UInt8](d)
                live = BluetoothLive(on: b[0] & 0x01 != 0, phoneConnected: b[0] & 0x08 != 0,
                                     memoryHeldElsewhere: b[0] & 0x40 != 0, bonds: Int(b[25]))
            }
            DispatchQueue.main.async {
                self.bluetooth = config
                self.bluetoothLive = live
            }
        }
    }

    func setWiFiEnabled(_ on: Bool, then done: @escaping () -> Void) {
        write(VC.RADIO.WIFI_ENABLE, Data([on ? 1 : 0]), then: done)
    }

    func setBluetooth(_ config: Bluetooth, then done: @escaping () -> Void) {
        write(VC.RADIO.BT_CONFIG, Data([config.raw]), then: { [self] in refresh(); done() })
    }

    private func write(_ command: VendorCommand, _ data: Data, then done: @escaping () -> Void) {
        guard !busy, canWrite() else { return }
        busy = true
        lastError = nil
        queue.async { [self] in
            let status = transport.setAndWait(command, data: data)
            DispatchQueue.main.async {
                self.busy = false
                if status != .ok {
                    self.lastError = WiFiAdoptionError.deviceRefused(status).userMessage
                }
                done()
            }
        }
    }
}

// MARK: - Settings page (app wiring)

/// The page as Settings shows it: one adoption model on the app's transport.
struct WirelessSettingsTab: View {
    @ObservedObject private var vm = AppState.shared.viewModel
    @ObservedObject private var linkStatus = AppState.shared.linkStatus
    @StateObject private var adoption = WiFiAdoption(transport: AppState.shared.transport,
                                                     isLocalUSB: WirelessSettingsTab.isLocalUSB)
    @StateObject private var switches = WirelessSwitches(transport: AppState.shared.transport,
                                                         canWrite: WirelessSettingsTab.isLocalUSB)

    /// Adoption sends the passphrase and token, which only a local USB board may receive.
    static func isLocalUSB() -> Bool {
        let status = AppState.shared.linkStatus
        return status.link != .wifi && !status.viaHub && !AppState.shared.transport.isRemoteActive
    }

    var body: some View {
        WirelessSettingsView(adoption: adoption, switches: switches,
                             readOnlyReason: readOnlyReason,
                             wifiHost: linkStatus.link == .wifi ? linkStatus.wifiHost : nil,
                             onAdoptionChanged: { AppState.shared.wifiAdoptionChanged() })
            .onChange(of: vm.selectedDevice) { _, _ in reload() }
            .onAppear { reload() }
    }

    private var readOnlyReason: String? {
        if linkStatus.link == .wifi { return WirelessSettingsView.overWiFiBanner }
        return Self.isLocalUSB() ? nil : WiFiAdoptionError.notOverUSB.userMessage
    }

    private func reload() {
        switches.refresh()
        adoption.refresh()
    }
}

// MARK: - Page

struct WirelessSettingsView: View {
    @ObservedObject var adoption: WiFiAdoption
    @ObservedObject var switches: WirelessSwitches
    /// Non-nil: every control is disabled and this shows as a banner.
    var readOnlyReason: String?
    /// The address this Mac reaches the device at, when that is over Wi-Fi.
    var wifiHost: String?
    var onAdoptionChanged: () -> Void = {}

    static let overWiFiBanner = "Connect the device over USB to change wireless settings. Changes made over Wi-Fi could cut off the connection they travel on."

    /// Copy for a reset's confirmation alert.
    struct Confirmation {
        var title: String
        var message: String
        var action: String
    }

    static func confirmation(_ reset: WirelessReset) -> Confirmation {
        switch reset {
        case .bluetoothPairings:
            return Confirmation(
                title: "Forget all Bluetooth pairings?",
                message: "Every paired phone is removed from the device, and a phone connected now is disconnected. Before a phone can pair again, forget the device in that phone's Bluetooth settings.",
                action: "Forget Pairings")
        case .everything:
            return Confirmation(
                title: "Reset wireless settings?",
                message: "This removes the stored Wi-Fi network, turns off Wi-Fi control and Bluetooth audio, forgets every Bluetooth pairing and sets the country back to automatic.\n\nThis Mac can no longer reach the device over Wi-Fi until Wi-Fi control is turned on again over USB. Each phone must also forget the device in its own Bluetooth settings before it can pair again.",
                action: "Reset")
        }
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

    @State private var showingJoin = false
    @State private var confirmingRegenerate = false
    /// The network a join was started for, for the progress and error lines.
    @State private var joinSSID: String?
    /// Which section a failure from a shared error case belongs under.
    @State private var lastAction: Area = .network
    @State private var btDraft = WirelessSwitches.Bluetooth()
    @State private var btStatus: (message: String, isError: Bool)?
    /// The confirmation line under a reset that finished.
    @State private var resetDone: (area: Area, message: String)?

    enum Area { case network, control, bluetooth, reset }

    private var readOnly: Bool { readOnlyReason != nil }
    private var snap: RadioSnapshot? { adoption.snapshot }
    private var locked: Bool { readOnly || adoption.isWorking || switches.busy || adoption.pendingReset != nil }
    /// Over Wi-Fi adoption reads nothing, but the link itself proves control is on with this Mac's token.
    private var reachedOverWiFi: Bool { snap == nil && wifiHost != nil }

    var body: some View {
        Form {
            if let readOnlyReason { banner(readOnlyReason) }
            if adoption.state == .radioAbsent {
                Section {
                    Text("The radio did not start. Restart the device; if this persists, reinstall the firmware.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } header: {
                    Label("Wi-Fi Network", systemImage: "wifi")
                }
            } else {
                networkSection
                controlSection
            }
            bluetoothSection
            if adoption.state != .radioAbsent { resetSection }

            Section {
                Text("Wireless settings change only over USB. Over Wi-Fi this page is read-only, so a setting can never cut off the link it travels on.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingJoin) {
            WirelessJoinSheet(adoption: adoption, initialSSID: snap?.ssid ?? joinSSID ?? "",
                              canForget: snap?.ssid != nil,
                              onJoin: { joinSSID = $0; lastAction = .network },
                              onForget: { lastAction = .network; adoption.forgetNetwork() })
        }
        .alert("Replace the access token?", isPresented: replaceAlertBinding) {
            Button("Replace", role: .destructive) {
                lastAction = .control
                if adoption.state == .needsTokenReplaceConfirmation {
                    adoption.confirmReplaceToken()
                } else {
                    adoption.regenerateToken()
                }
                confirmingRegenerate = false
            }
            Button("Cancel", role: .cancel) {
                if adoption.state == .needsTokenReplaceConfirmation { adoption.declineReplaceToken() }
                confirmingRegenerate = false
            }
        } message: {
            Text("Any other Mac using the current token loses Wi-Fi access to this device until it is set up again over USB.")
        }
        .alert(pendingConfirmation?.title ?? "", isPresented: resetAlertBinding, presenting: pendingConfirmation) { c in
            Button(c.action, role: .destructive) {
                resetDone = nil
                adoption.confirmReset()
            }
            Button("Cancel", role: .cancel) { adoption.cancelReset() }
        } message: { c in
            Text(c.message)
        }
        .onChange(of: adoption.state) { old, new in
            switch (old, new) {
            case (.enablingControl, .controlOn), (.forgettingNetwork, .ready):
                onAdoptionChanged()
            case (.forgettingPairings, _):
                switches.refresh()
                if case .ready = new {
                    resetDone = (.bluetooth, "Pairings forgotten. Forget the device on each phone before pairing it again.")
                }
            case (.resettingWireless, _):
                // Console's token and record are gone once the device accepted the reset, even if the wait failed.
                switches.refresh()
                onAdoptionChanged()
                if case .ready = new { resetDone = (.reset, "Wireless settings reset") }
            default:
                break
            }
        }
        .onAppear { if let bt = switches.bluetooth { btDraft = bt } }
        .onReceive(switches.$bluetooth) { new in
            // Fires before the property changes: a draft still equal to the old value has no edits.
            if let new, btDraft == (switches.bluetooth ?? WirelessSwitches.Bluetooth()) { btDraft = new }
        }
    }

    private var pendingConfirmation: Confirmation? { adoption.pendingReset.map(Self.confirmation) }

    private var resetAlertBinding: Binding<Bool> {
        Binding(get: { adoption.pendingReset != nil },
                set: { if !$0 { adoption.cancelReset() } })
    }

    private var replaceAlertBinding: Binding<Bool> {
        Binding(get: { confirmingRegenerate || adoption.state == .needsTokenReplaceConfirmation },
                set: { if !$0 { confirmingRegenerate = false } })
    }

    // MARK: Wi-Fi Network

    @ViewBuilder
    private var networkSection: some View {
        Section {
            settingRow(title: "Network", icon: "wifi") {
                networkDetail
            } control: {
                HStack(spacing: 10) {
                    if let ssid = snap?.ssid {
                        Text(ssid)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Button(snap?.ssid == nil && !reachedOverWiFi ? "Choose..." : "Change...") { showingJoin = true }
                        .disabled(locked)
                }
            }

            if let ip = snap?.ipAddress ?? wifiHost {
                settingRow(title: "Address", icon: "network") {
                    EmptyView()
                } control: {
                    Text(ip)
                        .font(.body.monospacedDigit())
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
            }

            Toggle(isOn: Binding(get: { snap?.wifiEnabled ?? reachedOverWiFi },
                                 set: { on in switches.setWiFiEnabled(on) { adoption.refresh() } })) {
                settingLabel(title: "Join This Network", icon: "power") {
                    Text("Off keeps the network stored but leaves Wi-Fi idle.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .toggleStyle(.switch)
            .disabled(locked || snap == nil)

            if let line = errorLine(for: .network) { errorRow(line) }
            if let err = switches.lastError { errorRow((err, nil)) }
        } header: {
            sectionHeader("Wi-Fi Network", icon: "wifi", loading: adoption.state == .reading)
        }
    }

    @ViewBuilder
    private var networkDetail: some View {
        if case .joining(let stage) = adoption.state {
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(Self.joiningText(stage, ssid: joinSSID ?? snap?.ssid))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        } else if reachedOverWiFi {
            detailText("Connected over Wi-Fi")
        } else if let snap {
            let (text, color) = Self.networkStatus(snap)
            Text(text).font(.caption2).foregroundColor(color)
        } else {
            detailText("Not set")
        }
    }

    // MARK: Wi-Fi Control

    @ViewBuilder
    private var controlSection: some View {
        let enabled = snap?.controlEnabled ?? reachedOverWiFi
        let live = snap?.controlLive ?? reachedOverWiFi
        Section {
            headerRow(title: "Enable Wi-Fi Control",
                      detail: "Lets this Mac control the device over Wi-Fi.",
                      pill: Self.pill(live: live, configEnabled: enabled),
                      warning: enabled && !live && snap?.wifiState != .joined
                        ? "Inactive until the device joins a network." : nil,
                      isOn: Binding(get: { enabled }, set: { on in
                          lastAction = .control
                          if on { adoption.enableControl() } else { adoption.disableControl() }
                      }))
            .disabled(locked || snap == nil)

            if enabled {
                tokenRow
                if snap != nil {
                    settingRow(title: "Port", icon: "number") {
                        detailText("UDP port the device listens on.")
                    } control: {
                        Text(portText)
                            .font(.body.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
            }

            if let line = errorLine(for: .control) { errorRow(line) }
            if adoption.state == .controlOn {
                statusLine("Saved to the device", isError: false)
            }
        } header: {
            sectionHeader("Wi-Fi Control", icon: "antenna.radiowaves.left.and.right",
                          loading: adoption.state == .enablingControl || adoption.state == .disablingControl)
        }
    }

    @ViewBuilder
    private var tokenRow: some View {
        let state = snap?.tokenState ?? (reachedOverWiFi ? .setOnThisMac : .notSet)
        settingRow(title: "Access Token", icon: "key") {
            switch state {
            case .setOnThisMac: detailText("Set on this Mac")
            case .notSet: detailText("Not set")
            case .setByAnotherMac:
                Text("Set by another Mac. Regenerate to control it from this Mac; the other Mac then loses access.")
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } control: {
            Button(state == .notSet ? "Set Up" : "Regenerate") {
                lastAction = .control
                if state == .notSet { adoption.enableControl() } else { confirmingRegenerate = true }
            }
            .disabled(locked || snap == nil)
        }
    }

    private var portText: String {
        guard let snap else { return "" }
        let port = snap.port != 0 ? snap.port : WiFiTuning.defaultPort
        return snap.storedPort == 0 ? "\(port) (default)" : "\(port)"
    }

    // MARK: Bluetooth Audio

    @ViewBuilder
    private var bluetoothSection: some View {
        let stored = switches.bluetooth
        let live = switches.bluetoothLive
        let dirty = stored != nil && btDraft != stored
        Section {
            headerRow(title: "Enable Bluetooth Audio",
                      detail: "Lets phones play audio to the device over Bluetooth.",
                      pill: Self.pill(live: live.on && !live.memoryHeldElsewhere, configEnabled: stored?.sink ?? false),
                      warning: (stored?.sink ?? false) && live.memoryHeldElsewhere
                        ? "Inactive while another wireless input is in use." : nil,
                      isOn: $btDraft.sink)
            .disabled(locked || stored == nil)

            if btDraft.sink {
                Toggle(isOn: $btDraft.discoverable) {
                    settingLabel(title: "Discoverable", icon: "eye") {
                        detailText("Phones nearby can find the device to pair.")
                    }
                }
                .toggleStyle(.switch)
                .disabled(locked)

                Toggle(isOn: $btDraft.connectable) {
                    settingLabel(title: "Connectable", icon: "link") {
                        detailText("Paired phones can connect.")
                    }
                }
                .toggleStyle(.switch)
                .disabled(locked)
            }

            // Pairings outlive the sink switch, so the row stays while any are stored.
            if btDraft.sink || live.bonds > 0 {
                settingRow(title: "Paired Phones", icon: "iphone") {
                    detailText(Self.pairedText(live.bonds) + (live.phoneConnected ? ", one connected now" : ""))
                } control: {
                    Button("Forget Bluetooth Pairings...") {
                        resetDone = nil
                        adoption.requestReset(.bluetoothPairings)
                    }
                    .disabled(!Self.canForgetPairings(bonds: live.bonds, locked: locked || stored == nil))
                    .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")
                }
            }
            if let line = errorLine(for: .bluetooth) { errorRow(line) }
            if let done = resetDone, done.area == .bluetooth, adoption.state != .forgettingPairings {
                statusLine(done.message, isError: false)
            }

            applyRow(dirty: dirty, applying: switches.busy) {
                btStatus = nil
                switches.setBluetooth(btDraft) {
                    btStatus = switches.lastError.map { ($0, true) } ?? ("Saved to the device", false)
                }
            } revert: {
                if let stored { btDraft = stored }
                btStatus = nil
            }
        } header: {
            sectionHeader("Bluetooth Audio", icon: "dot.radiowaves.left.and.right",
                          loading: adoption.state == .forgettingPairings)
        }
    }

    // MARK: Reset

    @ViewBuilder
    private var resetSection: some View {
        Section {
            settingRow(title: "Reset Wireless Settings", icon: "arrow.counterclockwise") {
                Text("Removes the network, turns off Wi-Fi control and forgets every Bluetooth pairing.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } control: {
                HStack(spacing: 8) {
                    if adoption.state == .resettingWireless { ProgressView().controlSize(.small) }
                    Button("Reset...") {
                        resetDone = nil
                        adoption.requestReset(.everything)
                    }
                    .disabled(locked || snap == nil)
                    .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")
                }
            }
            if let line = errorLine(for: .reset) { errorRow(line) }
            if let done = resetDone, done.area == .reset, adoption.state != .resettingWireless {
                statusLine(done.message, isError: false)
            }
        }
    }

    // MARK: Copy

    static func joiningText(_ stage: WiFiJoinStage, ssid: String?) -> String {
        switch stage {
        case .settingCountry: return "Setting the country..."
        case .sendingNetwork: return "Sending the network..."
        case .saving: return "Saving to the device..."
        case .connecting, .waitingForAddress: return "Connecting to \(ssid ?? "the network")..."
        }
    }

    static func signalWord(_ rssi: Int) -> String {
        rssi >= -60 ? "good" : rssi >= -72 ? "fair" : "weak"
    }

    static func networkStatus(_ s: RadioSnapshot) -> (String, Color) {
        guard let ssid = s.ssid else { return ("Not set", .secondary) }
        if !s.wifiEnabled { return ("Wi-Fi is off. The device will not join any network.", .secondary) }
        switch s.wifiState {
        case .joined:
            guard s.ipAddress != nil else { return ("Connected, waiting for an address from the router", .orange) }
            var text = "Connected"
            if let rssi = s.rssi { text += ", signal \(signalWord(rssi)) (\(rssi) dBm)" }
            if let ch = s.channel { text += ", channel \(ch)" }
            return (text, .secondary)
        case .joining, .waitRadio: return ("Connecting to \(ssid)...", .secondary)
        case .retryWait: return ("Retrying \(ssid): \(s.wifiReason.text)", .orange)
        case .failed: return ("Could not join \(ssid) (\(s.wifiReason.text)).", .red)
        case .off, .other: return (ssid, .secondary)
        }
    }

    /// The red line under a section for the adoption's failure, with an optional tooltip.
    private func errorLine(for area: Area) -> (String, String?)? {
        guard case .failed(let error) = adoption.state, error != .notOverUSB || !readOnly else { return nil }
        let ssid = joinSSID ?? snap?.ssid ?? "The network"
        let owner: Area
        let line: (String, String?)
        switch error {
        case .wrongPassphrase:
            owner = .network; line = ("The password was not accepted. Check it and try again.", nil)
        case .networkNotFound:
            owner = .network; line = ("\(ssid) was not found. Check the name and that the network is in range.", nil)
        case .noAddress:
            owner = .network; line = ("Joined \(ssid) but the router gave no address. Check that DHCP is on.", nil)
        case .joinFailed(let reason):
            owner = .network; line = ("Could not join \(ssid).", reason.text)
        case .invalidSSID, .invalidPassphrase, .invalidCountry:
            owner = .network; line = (error.userMessage, nil)
        case .tokenUnknownHere, .keychainUnavailable, .invalidPort:
            owner = .control; line = (error.userMessage, nil)
        default:
            switch adoption.lastReset {
            case .bluetoothPairings: owner = .bluetooth
            case .everything: owner = .reset
            case nil: owner = lastAction
            }
            line = (error.userMessage, nil)
        }
        return owner == area ? line : nil
    }

    static func pill(live: Bool, configEnabled: Bool) -> (String, Color) {
        live ? ("Active", .green) : configEnabled ? ("Inactive", .orange) : ("Disabled", .secondary)
    }

    // MARK: Row helpers (as ControlInterfacesSettingsTab)

    private func banner(_ text: String) -> some View {
        Section {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "cable.connector")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .frame(width: 16)
                Text(text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func sectionHeader(_ title: String, icon: String, loading: Bool) -> some View {
        HStack(spacing: 6) {
            Label(title, systemImage: icon)
            if loading { ProgressView().controlSize(.mini) }
        }
    }

    private func detailText(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundColor(.secondary)
    }

    private func settingLabel<Detail: View>(title: String, icon: String,
                                            @ViewBuilder detail: () -> Detail) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.body)
                detail()
            }
        }
    }

    private func settingRow<Detail: View, Control: View>(title: String, icon: String,
                                                         @ViewBuilder detail: () -> Detail,
                                                         @ViewBuilder control: () -> Control) -> some View {
        HStack {
            settingLabel(title: title, icon: icon, detail: detail)
            Spacer(minLength: 8)
            control()
        }
    }

    private func headerRow(title: String, detail: String, pill: (String, Color), warning: String?,
                           isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                Text(detail).font(.caption).foregroundColor(.secondary)
                if let warning {
                    Text(warning).font(.caption2).foregroundColor(.orange)
                }
            }
            Spacer()
            Text(pill.0)
                .font(.caption2.weight(.medium))
                .foregroundStyle(pill.1)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(pill.1.opacity(0.15)))
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }

    private func errorRow(_ line: (String, String?)) -> some View {
        Label(line.0, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundColor(.red)
            .help(line.1 ?? "")
    }

    private func statusLine(_ message: String, isError: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundColor(isError ? .orange : .green)
            Text(message).foregroundColor(isError ? .orange : .secondary)
        }
        .font(.caption)
    }

    private func applyRow(dirty: Bool, applying: Bool, apply: @escaping () -> Void,
                          revert: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            if let btStatus, !dirty {
                statusLine(btStatus.message, isError: btStatus.isError)
            } else if dirty {
                Text("Unapplied changes").font(.caption).foregroundColor(.secondary)
            }
            Spacer(minLength: 8)
            if applying { ProgressView().controlSize(.small) }
            Button("Revert", action: revert)
                .buttonStyle(.plain)
                .foregroundColor(dirty ? .accentColor : .secondary.opacity(0.5))
                .disabled(!dirty || applying)
            Button("Apply", action: apply)
                .disabled(!dirty || locked)
        }
    }
}

// MARK: - Join sheet

/// The passphrase lives only in this sheet's state: passed straight to
/// `join`, never stored, and cleared on close and on success.
struct WirelessJoinSheet: View {
    @ObservedObject var adoption: WiFiAdoption
    var initialSSID: String
    var canForget: Bool
    var onJoin: (String) -> Void
    var onForget: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var ssid = ""
    @State private var passphrase = ""
    @State private var reveal = false
    @State private var security: WiFiSecurity = .auto
    @State private var country = ""
    @State private var started = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Join a Wi-Fi Network").font(.headline)

            Form {
                TextField("Network name", text: $ssid, prompt: Text("ExampleNet"))
                Group {
                    if reveal {
                        TextField("Password", text: $passphrase)
                    } else {
                        SecureField("Password", text: $passphrase)
                    }
                }
                .disabled(security == .open)
                Toggle("Show password", isOn: $reveal)
                    .toggleStyle(.checkbox)
                Picker("Security", selection: $security) {
                    Text("Automatic").tag(WiFiSecurity.auto)
                    Text("None").tag(WiFiSecurity.open)
                    Text("WPA2").tag(WiFiSecurity.wpa2)
                    Text("WPA3").tag(WiFiSecurity.wpa3)
                    Text("WPA2/WPA3").tag(WiFiSecurity.wpa2wpa3)
                }
                TextField("Country", text: $country, prompt: Text("Automatic"))
                    .help("Two-letter country code, for the channels the radio may use.")
            }
            .formStyle(.columns)
            .disabled(adoption.isWorking)

            HStack(spacing: 6) {
                if started, case .joining(let stage) = adoption.state {
                    ProgressView().controlSize(.small)
                    Text(WirelessSettingsView.joiningText(stage, ssid: ssid))
                        .foregroundColor(.secondary)
                } else if started, case .failed(let error) = adoption.state {
                    Label(Self.failureText(error, ssid: ssid), systemImage: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.caption)
            .frame(minHeight: 16, alignment: .leading)

            HStack {
                if canForget {
                    Button("Forget Network") { onForget(); close() }
                        .disabled(adoption.isWorking)
                }
                Spacer()
                Button("Cancel") { close() }
                    .keyboardShortcut(.cancelAction)
                Button("Join") { join() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid || adoption.isWorking)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { ssid = initialSSID }
        .onDisappear { passphrase = "" }
        .onChange(of: adoption.state) { _, new in
            if started, new == .joined { close() }
        }
    }

    private var isValid: Bool {
        guard (1...32).contains(ssid.utf8.count) else { return false }
        let cc = country.trimmingCharacters(in: .whitespaces)
        guard cc.isEmpty || (cc.count == 2 && cc.allSatisfy { $0.isLetter && $0.isASCII }) else { return false }
        if security == .open || passphrase.isEmpty { return security == .open || security == .auto }
        let n = passphrase.utf8.count
        return (8...63).contains(n) || (n == 64 && passphrase.allSatisfy(\.isHexDigit))
    }

    private func join() {
        started = true
        onJoin(ssid)
        let cc = country.trimmingCharacters(in: .whitespaces)
        adoption.join(ssid: ssid, passphrase: security == .open ? "" : passphrase,
                      security: security, country: cc.isEmpty ? nil : cc)
    }

    private func close() {
        passphrase = ""
        dismiss()
    }

    static func failureText(_ error: WiFiAdoptionError, ssid: String) -> String {
        switch error {
        case .wrongPassphrase: return "The password was not accepted. Check it and try again."
        case .networkNotFound: return "\(ssid) was not found. Check the name and that the network is in range."
        case .noAddress: return "Joined \(ssid) but the router gave no address. Check that DHCP is on."
        case .joinFailed: return "Could not join \(ssid)."
        default: return error.userMessage
        }
    }
}
