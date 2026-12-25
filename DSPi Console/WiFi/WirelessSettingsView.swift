//
//  WirelessSettingsView.swift
//  DSPi Console
//
//  Settings > Wireless: the device's Wi-Fi network, Wi-Fi and Bluetooth
//  control, and the wireless reset.  Wireless audio sources are inputs, on the
//  Inputs page (BluetoothInputSection.swift, WiFiInputsSection.swift).  Shape and copy: Documentation/wifi_device_ux_shape.md.
//

import SwiftUI
import Combine

// MARK: - Radio switches

/// The stored radio switches adoption does not cover: joining the stored
/// network (RADIO.WIFI_ENABLE) and the wireless audio sources (RADIO.WL_SOURCES).
final class WirelessSwitches: ObservableObject {
    /// The Bluetooth row's settings bits, as edited on the Inputs page.
    struct Bluetooth: Equatable {
        static let knownBits: UInt8 = 0x0F

        var sink = false
        var discoverable = false
        var connectable = false
        var autoSwitch = false
        /// Bits this Console does not know, written back as read: the device
        /// reported them, so it accepts them.
        var otherBits: UInt8 = 0

        init(raw: UInt8) {
            sink = raw & WirelessSources.Bit.enabled != 0
            discoverable = raw & WirelessSources.Bit.discoverable != 0
            connectable = raw & WirelessSources.Bit.connectable != 0
            autoSwitch = raw & WirelessSources.Bit.autoSwitch != 0
            otherBits = raw & ~Self.knownBits
        }

        init() {}

        var raw: UInt8 {
            (sink ? WirelessSources.Bit.enabled : 0) | (discoverable ? WirelessSources.Bit.discoverable : 0)
                | (connectable ? WirelessSources.Bit.connectable : 0)
                | (autoSwitch ? WirelessSources.Bit.autoSwitch : 0) | otherBits
        }
    }

    /// From RADIO.BT_AUDIO_STATUS: byte 0, the bond count at 25, and from 168
    /// the playout, which is zero unless Bluetooth is the input source.
    struct BluetoothLive: Equatable {
        var on = false
        var deviceConnected = false
        var memoryHeldElsewhere = false
        var bonds = 0
        var isInputSource = false
        var playing = false
        var rateHz = 0

        init() {}

        init(on: Bool, deviceConnected: Bool = false, memoryHeldElsewhere: Bool = false, bonds: Int = 0,
             isInputSource: Bool = false, playing: Bool = false, rateHz: Int = 0) {
            self.on = on
            self.deviceConnected = deviceConnected
            self.memoryHeldElsewhere = memoryHeldElsewhere
            self.bonds = bonds
            self.isInputSource = isInputSource
            self.playing = playing
            self.rateHz = rateHz
        }

        init?(status d: Data) {
            guard d.count > 25 else { return nil }
            let b = [UInt8](d)
            self.init(on: b[0] & 0x01 != 0, deviceConnected: b[0] & 0x08 != 0,
                      memoryHeldElsewhere: b[0] & 0x40 != 0, bonds: Int(b[25]))
            if b.count >= 232 {
                isInputSource = b[169] & 0x01 != 0
                playing = b[169] & 0x02 != 0
                rateHz = Int(b[228]) | Int(b[229]) << 8 | Int(b[230]) << 16 | Int(b[231]) << 24
            }
        }
    }

    /// Room for eight rows: the device answers only the rows it has, so a firmware adding one needs no app change.
    static let replyLength: UInt16 = 4 + 4 * 8

    /// The whole source list as last read; nil before a read or when it failed.
    @Published private(set) var sources: WirelessSources?
    /// The device lacks RADIO.WL_SOURCES (1.1.7 beta 3 and earlier), so its
    /// wireless source settings cannot be read or changed by this Console.
    @Published private(set) var needsFirmwareUpdate = false
    /// The Bluetooth row's settings in effect, nil when that row is not built.
    @Published private(set) var bluetooth: Bluetooth?
    @Published private(set) var bluetoothLive = BluetoothLive()
    /// Unapplied Bluetooth edits.  A refresh keeps them; only a confirmed
    /// pairing or wireless reset, or another device, replaces them.
    @Published private(set) var bluetoothEdits: Bluetooth?
    /// Wi-Fi input row writes not yet seen in a read (WiFiInputs.swift).
    @Published private(set) var wifiPending = WiFiInputsPending()
    @Published private(set) var wifiInputsWriting = 0
    private var wifiPendingGeneration: UInt64 = 0
    private var editsGeneration: UInt64 = 0
    @Published private(set) var busy = false
    /// Split by switch, so each page shows only its own write's failure.
    @Published private(set) var wifiError: String?
    @Published private(set) var bluetoothError: String?
    /// The first refused Wi-Fi input write, shown under its own row.
    @Published private(set) var wifiInputsError: WiFiInputsRefusal?
    /// RADIO.VBAN_NAME as last read; nil while the VBAN row is not built or the read failed.
    @Published private(set) var vbanName: VbanStreamName?
    @Published private(set) var vbanNamePending = VbanNamePending()
    @Published private(set) var vbanNameError: String?
    @Published private(set) var vbanNameWriting = 0

    private let transport: DeviceTransport
    private let canWrite: () -> Bool
    private let queue = DispatchQueue(label: "com.weeblabs.dspi-console.wireless-switches")
    private var resetWatch: AnyCancellable?
    /// How long after a write the list is re-read while a row's write is still queued.
    var queuedPollInterval: TimeInterval = 0.25
    private let queuedPollLimit = 24

    init(transport: DeviceTransport, canWrite: @escaping () -> Bool) {
        self.transport = transport
        self.canWrite = canWrite
    }

    var bluetoothRow: WirelessSources.Row? { sources?.row(WirelessSources.bluetooth).flatMap { $0.isBuilt ? $0 : nil } }

    /// The Bluetooth row reports an auto switch; firmware without it would refuse the bit.
    var autoSwitchSupported: Bool { bluetoothRow?.caps.contains(.autoSwitch) == true }

    /// Re-reads after a pairing or wireless reset ends, whichever page started
    /// it.  Both run only once the user confirmed, so the device's new state
    /// replaces unapplied edits unless the device refused the reset.
    func follow(_ adoption: WiFiAdoption) {
        var previous = adoption.state
        resetWatch = adoption.$state.sink { [weak self] new in
            defer { previous = new }
            guard previous != new, previous == .forgettingPairings || previous == .resettingWireless else { return }
            if case .failed = new { self?.refresh() } else { self?.refresh(discardingEdits: true) }
        }
    }

    /// What the Bluetooth controls show: the edits, else the settings in effect.
    var bluetoothDraft: Bluetooth { bluetoothEdits ?? bluetooth ?? Bluetooth() }
    var bluetoothDirty: Bool { bluetooth != nil && bluetoothEdits != nil }

    func editBluetooth(_ value: Bluetooth) {
        guard let stored = bluetooth else { return }
        bluetoothEdits = value == stored ? nil : value
        editsGeneration = transport.generation
    }

    func revertBluetooth() { bluetoothEdits = nil }

    /// The Wi-Fi Inputs section's rows, with this Console's unread writes over the device's values.
    func wifiInputs(inputSource: Int?) -> WiFiInputs {
        WiFiInputs(sources: sources, pending: wifiPending.settings, inputSource: inputSource,
                   vbanName: vbanName.map { vbanNamePending.name ?? $0.inEffect })
    }

    func refresh(discardingEdits: Bool = false) { refresh(discardingEdits: discardingEdits, polls: 0) }

    /// `polls` > 0 re-reads again while any row still has a write queued, so a
    /// pending save clears on its own once the device has written it.
    private func refresh(discardingEdits: Bool, polls: Int) {
        let readAfter = wifiPending.seq
        let nameReadAfter = vbanNamePending.seq
        queue.async { [self] in
            let generation = transport.generation
            let missing = transport.implements(VC.RADIO.WL_SOURCES, set: false) == false
            let list = missing ? nil
                : transport.getData(VC.RADIO.WL_SOURCES, length: Self.replyLength).flatMap(WirelessSources.init(reply:))
            let live = transport.getData(VC.RADIO.BT_AUDIO_STATUS, length: 256).flatMap(BluetoothLive.init(status:))
            // Firmware that builds the VBAN row has the name command; older firmware is never asked.
            let name = list?.row(WirelessSources.vban)?.isBuilt == true
                && transport.implements(VC.RADIO.VBAN_NAME, set: false) != false
                ? transport.getData(VC.RADIO.VBAN_NAME, length: VbanStreamName.replyLength).flatMap(VbanStreamName.init(reply:))
                : nil
            DispatchQueue.main.async {
                self.needsFirmwareUpdate = missing
                self.apply(list, live: live, generation: generation, discardingEdits: discardingEdits)
                if self.wifiPendingGeneration == generation {
                    self.wifiPending.reconcile(readAfter: readAfter)
                } else if !self.wifiPending.entries.isEmpty {
                    self.wifiPending.clear()
                }
                self.vbanName = name
                if self.wifiPendingGeneration == generation, name != nil {
                    self.vbanNamePending.reconcile(readAfter: nameReadAfter)
                } else {
                    self.vbanNamePending.clear()
                }
                if polls > 0, list?.rows.contains(where: \.writeQueued) == true || name?.writeQueued == true {
                    DispatchQueue.main.asyncAfter(deadline: .now() + self.queuedPollInterval) {
                        guard self.transport.generation == generation else { return }
                        self.refresh(discardingEdits: false, polls: polls - 1)
                    }
                }
            }
        }
    }

    private func apply(_ list: WirelessSources?, live: BluetoothLive?, generation: UInt64, discardingEdits: Bool) {
        sources = list
        let bt = bluetoothRow.map { Bluetooth(raw: $0.inEffect) }
        bluetooth = bt
        bluetoothLive = live ?? BluetoothLive()
        // Edits made for another connection, or now matching the device, are no edits.
        let stale = discardingEdits || editsGeneration != generation
        if stale || bt == nil || bluetoothEdits == bt { bluetoothEdits = nil }
        if wifiPendingGeneration != generation { wifiInputsError = nil; vbanNameError = nil }
    }

    func setWiFiEnabled(_ on: Bool, then done: @escaping () -> Void) {
        write(VC.RADIO.WIFI_ENABLE, Data([on ? 1 : 0]), error: \.wifiError, then: done)
    }

    func setBluetooth(_ config: Bluetooth, then done: @escaping () -> Void) {
        var config = config
        if !autoSwitchSupported { config.autoSwitch = false }
        write(VC.RADIO.WL_SOURCES, WirelessSources.setPayload(source: WirelessSources.bluetooth, settings: config.raw),
              error: \.bluetoothError,
              refusal: { Self.refusalMessage($0, source: WirelessSources.bluetooth, turningOff: !config.sink) },
              then: { [self] in refresh(discardingEdits: false, polls: queuedPollLimit); done() })
    }

    /// Sends Wi-Fi input row SETs in order on the radio queue; each shows at once and stays until a read sees it.
    /// A refusal drops only its own row's value and words the first one.
    func writeWiFiInputs(_ writes: [(index: Int, settings: UInt8)], then done: @escaping () -> Void = {}) {
        guard !writes.isEmpty, canWrite() else { return }
        wifiInputsError = nil
        wifiPendingGeneration = transport.generation
        let tickets = writes.map { (index: $0.index, settings: $0.settings, seq: wifiPending.begin($0.index, settings: $0.settings)) }
        wifiInputsWriting += 1
        queue.async { [self] in
            var refused: [(index: Int, seq: UInt64, message: String)] = []
            for t in tickets {
                let status = transport.setAndWait(VC.RADIO.WL_SOURCES,
                                                  data: WirelessSources.setPayload(source: t.index, settings: t.settings))
                guard status != .ok else { continue }
                let off = t.settings & WirelessSources.Bit.enabled == 0
                refused.append((t.index, t.seq, Self.refusalMessage(status, source: t.index, turningOff: off)
                                ?? WiFiAdoptionError.deviceRefused(status).userMessage))
            }
            DispatchQueue.main.async {
                self.wifiInputsWriting -= 1
                for r in refused { self.wifiPending.failed(r.index, seq: r.seq) }
                if let first = refused.first { self.wifiInputsError = WiFiInputsRefusal(index: first.index, message: first.message) }
                self.refresh(discardingEdits: false, polls: self.queuedPollLimit)
                done()
            }
        }
    }

    /// Stores the VBAN stream name; it shows at once and stays until a read sees it.  No-op when unchanged.
    func writeVbanName(_ name: String, then done: @escaping () -> Void = {}) {
        let clean = VbanStreamName.sanitize(name)
        guard let current = vbanName, canWrite(), clean != (vbanNamePending.name ?? current.inEffect) else { return }
        vbanNameError = nil
        wifiPendingGeneration = transport.generation
        let seq = vbanNamePending.begin(clean)
        vbanNameWriting += 1
        queue.async { [self] in
            let status = transport.setAndWait(VC.RADIO.VBAN_NAME, data: VbanStreamName.setPayload(clean))
            DispatchQueue.main.async {
                self.vbanNameWriting -= 1
                if status != .ok {
                    self.vbanNamePending.failed(seq: seq)
                    self.vbanNameError = status == .vcUnsupported ? "This firmware does not include VBAN."
                        : WiFiAdoptionError.deviceRefused(status).userMessage
                }
                self.refresh(discardingEdits: false, polls: self.queuedPollLimit)
                done()
            }
        }
    }

    /// The refusals RADIO.WL_SOURCES documents, in words; nil falls back to the generic text.
    static func refusalMessage(_ status: LinkStatus, source: Int, turningOff: Bool) -> String? {
        switch status {
        case .vcState where turningOff:
            guard source != WirelessSources.bluetooth else { return BluetoothInputSection.inputSourceHoldsMessage }
            return WiFiInputs.inputHoldsMessage(WiFiInputs.protocolFor(source).name)
        case .vcUnsupported:
            return "This firmware does not include \(WirelessSources.name(source))."
        case .vcValue:
            return "This firmware does not accept that \(WirelessSources.name(source)) setting."
        default:
            return nil
        }
    }

    /// `refusal` words a refusal this write expects; nil falls back to the generic text.
    private func write(_ command: VendorCommand, _ data: Data,
                       error: ReferenceWritableKeyPath<WirelessSwitches, String?>,
                       refusal: @escaping (LinkStatus) -> String? = { _ in nil },
                       then done: @escaping () -> Void) {
        guard !busy, canWrite() else { return }
        busy = true
        self[keyPath: error] = nil
        queue.async { [self] in
            let status = transport.setAndWait(command, data: data)
            DispatchQueue.main.async {
                self.busy = false
                if status != .ok {
                    self[keyPath: error] = refusal(status) ?? WiFiAdoptionError.deviceRefused(status).userMessage
                }
                done()
            }
        }
    }
}

// MARK: - Settings page (app wiring)

/// The page as Settings shows it, on the radio models it shares with the Inputs page.
struct WirelessSettingsTab: View {
    @ObservedObject private var vm = AppState.shared.viewModel
    @ObservedObject private var linkStatus = AppState.shared.linkStatus
    @ObservedObject private var adoption = AppState.shared.wifiAdoption
    @ObservedObject private var switches = AppState.shared.wirelessSwitches
    @ObservedObject private var bluetooth = BluetoothControl.shared

    /// Adoption sends the passphrase and token, which only a local USB board may receive.
    static func isLocalUSB() -> Bool {
        let status = AppState.shared.linkStatus
        return status.link?.isWireless != true && !status.viaHub && !AppState.shared.transport.isRemoteActive
    }

    var body: some View {
        WirelessSettingsView(adoption: adoption, switches: switches,
                             readOnlyReason: readOnlyReason,
                             wifiHost: linkStatus.link == .wifi ? linkStatus.wifiHost : nil,
                             overBluetooth: linkStatus.link == .ble && !linkStatus.viaHub,
                             macBluetooth: MacBluetoothLine.current(bluetooth),
                             onAdoptionChanged: { AppState.shared.wifiAdoptionChanged() })
            .onChange(of: vm.selectedDevice) { _, _ in reload() }
            .onAppear { reload() }
            .task(id: isConnecting) { await followConnecting() }
    }

    /// The device is on its way onto its network, or waits for an address there.
    private var isConnecting: Bool {
        guard let s = adoption.snapshot, s.wifiEnabled, s.ssid != nil else { return false }
        switch s.wifiState {
        case .joining, .waitRadio: return true
        case .joined: return s.ipAddress == nil
        default: return false
        }
    }

    /// The device does not announce how that goes on, so it is read again for a while.
    private func followConnecting() async {
        guard isConnecting else { return }
        for _ in 0..<15 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            // Only over an earlier reading: a question or an action's result stays.
            guard case .ready = adoption.state else { continue }
            adoption.refresh()
        }
    }

    private var readOnlyReason: String? {
        if linkStatus.link == .wifi { return WirelessSettingsView.overWiFiBanner }
        if linkStatus.link == .ble { return WirelessSettingsView.overBluetoothBanner }
        return Self.isLocalUSB() ? nil
            : WirelessSettingsView.notOverUSBBanner(bluetoothControl: adoption.snapshot?.bleSupported == true)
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
    /// This Mac reaches the device over Bluetooth now.
    var overBluetooth = false
    /// Why this Mac cannot use Bluetooth, when Console would want it.
    var macBluetooth: MacBluetoothLine? = nil
    var onAdoptionChanged: () -> Void = {}

    static let overWiFiBanner = "Connect the device over USB to change wireless settings. Changes made over Wi-Fi could cut off the connection they travel on."
    static let overBluetoothBanner = "Connect the device over USB to change wireless settings. Changes made over Bluetooth could cut off the connection they travel on."
    static let notOverUSBWirelessBanner = "Connect the device over USB to change its wireless settings."

    /// Devices without BLE control keep the Wi-Fi wording.
    static func notOverUSBBanner(bluetoothControl: Bool) -> String {
        bluetoothControl ? notOverUSBWirelessBanner : WiFiAdoptionError.notOverUSB.userMessage
    }

    /// Copy for a reset's confirmation alert.
    struct Confirmation {
        var title: String
        var message: String
        var action: String
    }

    static func confirmation(_ reset: WirelessReset, bluetoothControl: Bool = false) -> Confirmation {
        switch reset {
        case .everything where bluetoothControl:
            return Confirmation(
                title: "Reset wireless settings?",
                message: "This removes the stored Wi-Fi network, the access token and every Bluetooth pairing, and turns off Wi-Fi control, Bluetooth control and the Bluetooth input.\n\nThis Mac can no longer reach this DSPi over Wi-Fi or Bluetooth until control is turned on again over USB. Once it is, any Console is allowed until the access token is required again. Each device that was paired must also forget this DSPi in its own Bluetooth settings before it can pair again.",
                action: "Reset")
        case .bluetoothPairings:
            return Confirmation(
                title: "Forget all Bluetooth pairings?",
                message: "Every paired device is removed from this DSPi, and a device connected now is disconnected. Before a device can pair again, forget this DSPi in that device's Bluetooth settings.",
                action: "Forget Pairings")
        case .everything:
            return Confirmation(
                title: "Reset wireless settings?",
                message: "This removes the stored Wi-Fi network, turns off Wi-Fi control and the Bluetooth input, and forgets every Bluetooth pairing.\n\nThis Mac can no longer reach this DSPi over Wi-Fi until Wi-Fi control is turned on again over USB. Each Bluetooth device must also forget this DSPi in its own Bluetooth settings before it can pair again.",
                action: "Reset")
        }
    }

    @State private var showingJoin = false
    @State private var confirmingRegenerate = false
    @State private var confirmingOpenMode = false
    /// The network a join was started for, for the progress and error lines.
    @State private var joinSSID: String?
    /// Which section a failure from a shared error case belongs under.
    @State private var lastAction: Area = .network
    /// The confirmation line under a reset that finished.
    @State private var resetDone: String?

    /// Where a failure shows.  `.bluetooth` failures belong to the Inputs page.
    enum Area { case network, control, bluetooth, reset }

    private var readOnly: Bool { readOnlyReason != nil }
    private var snap: RadioSnapshot? { adoption.snapshot }
    private var locked: Bool { readOnly || adoption.isWorking || switches.busy || adoption.pendingReset != nil }
    /// Over Wi-Fi adoption reads nothing, but the link itself proves control is on with this Mac's token.
    private var reachedOverWiFi: Bool { snap == nil && wifiHost != nil }
    /// The firmware offers BLE control; reaching it over Bluetooth proves that without a snapshot.
    private var hasBluetoothControl: Bool { snap?.bleSupported == true || overBluetooth }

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
                resetSection
            }

            Section {
                Text("Wireless settings change only over USB. Over Wi-Fi or Bluetooth this page is read-only, so a setting can never cut off the link it travels on.")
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
        .alert(openModeCopy.alertTitle, isPresented: $confirmingOpenMode) {
            Button("Allow", role: .destructive) {
                lastAction = .control
                adoption.setOpenMode(true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(openModeCopy.alertMessage)
        }
        .alert(resetConfirmation.title, isPresented: resetAlertBinding) {
            Button(resetConfirmation.action, role: .destructive) {
                resetDone = nil
                adoption.confirmReset()
            }
            Button("Cancel", role: .cancel) { adoption.cancelReset() }
        } message: {
            Text(resetConfirmation.message)
        }
        .onChange(of: adoption.state) { old, new in
            switch (old, new) {
            case (.enablingControl, .controlOn), (.forgettingNetwork, .ready), (.changingOpenMode, .ready),
                 (.enablingBluetooth, .ready):
                onAdoptionChanged()
            case (.resettingWireless, _):
                // Console's token and record are gone once the device accepted the reset, even if the wait failed.
                onAdoptionChanged()
                if case .ready = new { resetDone = "Wireless settings reset" }
            default:
                break
            }
        }
    }

    private var resetConfirmation: Confirmation {
        Self.confirmation(.everything, bluetoothControl: hasBluetoothControl)
    }

    static let resetCaption = "Removes the network, turns off Wi-Fi control and the Bluetooth input, and forgets every Bluetooth pairing."
    static let resetCaptionWithBluetoothControl = "Removes the network, the access token and every Bluetooth pairing, and turns off Wi-Fi control, Bluetooth control and the Bluetooth input."

    static let openModeTitle = "Allow Any Console on This Network"
    static let openModeCaption = "No access token is needed, so anything on this network can control this DSPi."
    static let openModeAlertTitle = "Allow any Console on this network?"
    static let openModeAlertMessage = "Any Mac or app on this network can then control this DSPi without an access token. Only one can control it at a time, and any of them can take control from another.\n\nTurn this off to require the access token again."
    static let tokenOpenText = "Not needed while any Console is allowed"
    static let tokenKeptText = "Set on this Mac. Not needed while any Console is allowed."

    /// Copy for the open-mode row and its alert.
    struct OpenModeCopy: Equatable {
        var title: String
        var caption: String
        var alertTitle: String
        var alertMessage: String
    }

    /// Open mode covers every control link that is on.  Wi-Fi alone keeps the original copy.
    static func openModeCopy(wifi: Bool, bluetooth: Bool) -> OpenModeCopy {
        let rest = " Only one can control it at a time, and any of them can take control from another.\n\nTurn this off to require the access token again."
        switch (wifi, bluetooth) {
        case (false, true):
            return OpenModeCopy(
                title: "Allow Any Console Over Bluetooth",
                caption: "No access token is needed, so anything in Bluetooth range can control this DSPi.",
                alertTitle: "Allow any Console over Bluetooth?",
                alertMessage: "Any Mac or app in Bluetooth range can then control this DSPi without an access token." + rest)
        case (true, true):
            return OpenModeCopy(
                title: "Allow Any Console Over Wi-Fi or Bluetooth",
                caption: "No access token is needed, so anything on this network or in Bluetooth range can control this DSPi.",
                alertTitle: "Allow any Console over Wi-Fi or Bluetooth?",
                alertMessage: "Any Mac or app on this network or in Bluetooth range can then control this DSPi without an access token." + rest)
        default:
            return OpenModeCopy(title: openModeTitle, caption: openModeCaption,
                                alertTitle: openModeAlertTitle, alertMessage: openModeAlertMessage)
        }
    }

    private var openModeCopy: OpenModeCopy {
        Self.openModeCopy(wifi: snap?.controlEnabled ?? reachedOverWiFi, bluetooth: snap?.bleEnabled ?? overBluetooth)
    }

    /// The Inputs page asks for the pairings reset itself, so only the full reset alerts here.
    private var resetAlertBinding: Binding<Bool> {
        Binding(get: { adoption.pendingReset == .everything },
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
            RadioRows.settingRow(title: "Network", icon: "wifi") {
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
                RadioRows.settingRow(title: "Address", icon: "network") {
                    EmptyView()
                } control: {
                    Text(ip)
                        .font(.body.monospacedDigit())
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
            }

            if let country = snap?.country {
                RadioRows.settingRow(title: "Country", icon: "flag") {
                    if country.refused {
                        Text(Self.countryRefusedNote).font(.caption2).foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        RadioRows.detailText(Self.countryCaption)
                    }
                } control: {
                    Text(Self.countryText(country))
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: Binding(get: { snap?.wifiEnabled ?? reachedOverWiFi },
                                 set: { on in switches.setWiFiEnabled(on) { adoption.refresh() } })) {
                RadioRows.settingLabel(title: "Join This Network", icon: "power") {
                    RadioRows.detailText("Off keeps the network stored but leaves Wi-Fi idle.")
                }
            }
            .toggleStyle(.switch)
            .disabled(locked || snap == nil)

            if let line = errorLine(for: .network) { RadioRows.errorRow(line) }
            if let err = switches.wifiError { RadioRows.errorRow((err, nil)) }
        } header: {
            RadioRows.sectionHeader("Wi-Fi Network", icon: "wifi", loading: adoption.state == .reading)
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
            RadioRows.detailText("Connected over Wi-Fi")
        } else if let snap {
            let (text, color) = Self.networkStatus(snap)
            Text(text).font(.caption2).foregroundColor(color)
        } else {
            RadioRows.detailText("Not set")
        }
    }

    // MARK: Wi-Fi Control

    @ViewBuilder
    private var controlSection: some View {
        let enabled = snap?.controlEnabled ?? reachedOverWiFi
        let live = snap?.controlLive ?? reachedOverWiFi
        let bleEnabled = snap?.bleEnabled ?? overBluetooth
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

            if hasBluetoothControl { bluetoothRow(enabled: bleEnabled) }

            // One token and one open mode serve both links.
            if enabled || bleEnabled {
                if let snap { openModeRow(snap) }
                tokenRow
            }
            if enabled {
                if snap != nil {
                    RadioRows.settingRow(title: "Port", icon: "number") {
                        RadioRows.detailText("UDP port the device listens on.")
                    } control: {
                        Text(portText)
                            .font(.body.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
            }

            if let line = errorLine(for: .control) { RadioRows.errorRow(line) }
            if adoption.state == .controlOn {
                RadioRows.statusLine("Saved to the device", isError: false)
            }
        } header: {
            RadioRows.sectionHeader(hasBluetoothControl ? "Wireless Control" : "Wi-Fi Control",
                                    icon: "antenna.radiowaves.left.and.right",
                                    loading: adoption.state == .enablingControl || adoption.state == .disablingControl
                                        || adoption.state == .changingOpenMode || adoption.state == .enablingBluetooth
                                        || adoption.state == .disablingBluetooth)
        }
    }

    /// The BLE bit of RADIO.CTRL_CONFIG.  Its SET is USB only; off USB the page banner says so.
    @ViewBuilder
    private func bluetoothRow(enabled: Bool) -> some View {
        let live = snap?.bleLive ?? overBluetooth
        headerRow(title: "Enable Bluetooth Control",
                  detail: "Lets this Mac control the device over Bluetooth when USB and Wi-Fi are out of reach.",
                  pill: Self.pill(live: live, configEnabled: enabled),
                  warning: nil,
                  isOn: Binding(get: { enabled }, set: { on in
                      lastAction = .control
                      if on { adoption.enableBluetoothControl() } else { adoption.disableBluetoothControl() }
                  }))
        .disabled(locked || snap == nil)
        if enabled, let macBluetooth { MacBluetoothRow(line: macBluetooth) }
    }

    /// USB only, like every setting here.  Turning it on asks first; turning it off does not.
    private func openModeRow(_ snap: RadioSnapshot) -> some View {
        Toggle(isOn: Binding(get: { snap.openMode }, set: { on in
            lastAction = .control
            if on { confirmingOpenMode = true } else { adoption.setOpenMode(false) }
        })) {
            let copy = Self.openModeCopy(wifi: snap.controlEnabled, bluetooth: snap.bleEnabled)
            RadioRows.settingLabel(title: copy.title, icon: "person.2") {
                Text(copy.caption)
                    .font(.caption2)
                    .foregroundColor(snap.openMode ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.switch)
        .disabled(locked)
    }

    @ViewBuilder
    private var tokenRow: some View {
        let state = snap?.tokenState ?? (reachedOverWiFi ? .setOnThisMac : .notSet)
        let open = snap?.openMode == true
        RadioRows.settingRow(title: "Access Token", icon: "key") {
            switch state {
            case _ where open && state != .setOnThisMac:
                RadioRows.detailText(Self.tokenOpenText)
            case .setOnThisMac:
                RadioRows.detailText(open ? Self.tokenKeptText : "Set on this Mac")
            case .notSet: RadioRows.detailText("Not set")
            case .setByAnotherMac:
                Text("Set by another Mac. Regenerate to control it from this Mac; the other Mac then loses access.")
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } control: {
            Button(state == .notSet ? "Set Up" : "Regenerate") {
                lastAction = .control
                // Nothing to replace yet, so no question; Wi-Fi control stays as it is.
                if state == .notSet { adoption.regenerateToken() } else { confirmingRegenerate = true }
            }
            .disabled(locked || snap == nil)
        }
    }

    private var portText: String {
        guard let snap else { return "" }
        let port = snap.port != 0 ? snap.port : WiFiTuning.defaultPort
        return snap.storedPort == 0 ? "\(port) (default)" : "\(port)"
    }

    // MARK: Reset

    @ViewBuilder
    private var resetSection: some View {
        Section {
            RadioRows.settingRow(title: "Reset Wireless Settings", icon: "arrow.counterclockwise") {
                Text(hasBluetoothControl ? Self.resetCaptionWithBluetoothControl : Self.resetCaption)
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
            if let line = errorLine(for: .reset) { RadioRows.errorRow(line) }
            if let resetDone, adoption.state != .resettingWireless {
                RadioRows.statusLine(resetDone, isError: false)
            }
        }
    }

    // MARK: Copy

    static let countryCaption = "Built into the firmware. Sets the channels the radio may use."
    static let countryRefusedNote = "The radio refused the firmware's country, so it uses worldwide channels only. Networks on some channels may not be found."

    /// The country in use, named in the Mac's language; XX is the radio's worldwide set.
    static func countryText(_ c: RadioReplies.WiFiCountry) -> String {
        if c.inUse == "XX" { return "Worldwide (XX)" }
        guard let name = Locale.current.localizedString(forRegionCode: c.inUse) else { return c.inUse }
        return "\(name) (\(c.inUse))"
    }

    static func joiningText(_ stage: WiFiJoinStage, ssid: String?) -> String {
        switch stage {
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

    private func errorLine(for area: Area) -> (String, String?)? {
        Self.failureLine(adoption, lastAction: lastAction, ssid: joinSSID ?? snap?.ssid, readOnly: readOnly, area: area)
    }

    /// The red line under `area` for the adoption's failure, with an optional tooltip.
    static func failureLine(_ adoption: WiFiAdoption, lastAction: Area, ssid: String?, readOnly: Bool,
                            area: Area) -> (String, String?)? {
        guard case .failed(let error) = adoption.state, error != .notOverUSB || !readOnly else { return nil }
        let ssid = ssid ?? "The network"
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
        case .invalidSSID, .invalidPassphrase:
            owner = .network; line = (error.userMessage, nil)
        case .tokenUnknownHere, .keychainUnavailable, .invalidPort, .bluetoothUnsupported:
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

    private func headerRow(title: String, detail: String, pill: (String, Color), warning: String?,
                           isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                Text(detail).font(.caption).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
}

// MARK: - This Mac's Bluetooth

/// One calm line for a Mac that cannot use Bluetooth now.  Nothing shows while it can.
enum MacBluetoothLine: Equatable {
    case off, denied, unsupported

    static func current(_ control: BluetoothControl) -> MacBluetoothLine? {
        if control.permissionDenied { return .denied }
        switch control.radioState {
        case .poweredOff: return .off
        case .unsupported: return .unsupported
        default: return nil
        }
    }

    var text: String {
        switch self {
        case .off: return "Bluetooth is off on this Mac."
        case .denied: return "Console is not allowed to use Bluetooth on this Mac."
        case .unsupported: return "This Mac has no Bluetooth LE. Console uses USB and Wi-Fi."
        }
    }

    var icon: String {
        switch self {
        case .off: return "power"
        case .denied: return "hand.raised"
        case .unsupported: return "nosign"
        }
    }

    /// Where the person fixes it, when they can.
    var settingsURL: URL? {
        switch self {
        case .off: return URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")
        case .denied: return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")
        case .unsupported: return nil
        }
    }
}

struct MacBluetoothRow: View {
    var line: MacBluetoothLine

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: line.icon)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .frame(width: 16)
            Text(line.text)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let url = line.settingsURL {
                Button("Open Settings") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }
}

// MARK: - Shared rows

/// Rows the Wireless page and the Inputs page's Bluetooth section share.
enum RadioRows {
    static func sectionHeader(_ title: String, icon: String, loading: Bool) -> some View {
        HStack(spacing: 6) {
            Label(title, systemImage: icon)
            if loading { ProgressView().controlSize(.mini) }
        }
    }

    static func detailText(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundColor(.secondary)
    }

    static func settingLabel<Detail: View>(title: String, icon: String,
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

    static func settingRow<Detail: View, Control: View>(title: String, icon: String,
                                                        @ViewBuilder detail: () -> Detail,
                                                        @ViewBuilder control: () -> Control) -> some View {
        HStack {
            settingLabel(title: title, icon: icon, detail: detail)
            Spacer(minLength: 8)
            control()
        }
    }

    static func errorRow(_ line: (String, String?)) -> some View {
        Label(line.0, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundColor(.red)
            .help(line.1 ?? "")
    }

    /// The text left of Revert and Apply: unapplied edits, a refusal, a write the
    /// device has queued but not yet stored, or the last write's success.
    @ViewBuilder
    static func applyStatus(dirty: Bool, queued: Bool, status: (message: String, isError: Bool)?) -> some View {
        if dirty {
            Text("Unapplied changes").font(.caption).foregroundColor(.secondary)
        } else if let status, status.isError {
            statusLine(status.message, isError: true)
        } else if queued {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(BluetoothInputSection.savingText).foregroundColor(.secondary)
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
        } else if let status {
            statusLine(status.message, isError: false)
        }
    }

    static func statusLine(_ message: String, isError: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundColor(isError ? .orange : .green)
            Text(message).foregroundColor(isError ? .orange : .secondary)
        }
        .font(.caption)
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
        if security == .open || passphrase.isEmpty { return security == .open || security == .auto }
        let n = passphrase.utf8.count
        return (8...63).contains(n) || (n == 64 && passphrase.allSatisfy(\.isHexDigit))
    }

    private func join() {
        started = true
        onJoin(ssid)
        adoption.join(ssid: ssid, passphrase: security == .open ? "" : passphrase, security: security)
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
