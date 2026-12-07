//
//  DSPi_ConsoleApp.swift
//  DSPi Console
//
//  Created by Troy Dunn-Higgins on 07/01/2026.
//

import SwiftUI
import os
import Combine
import UniformTypeIdentifiers

// MARK: - App State (Shared USB Device and View Model)
class AppState: ObservableObject {
    static let shared = AppState()
    let usb = USBDevice()

    /// The DSPi Link gateway.  It owns the USB device's command path; the local
    /// UI is session 1 on it, exactly like a remote client, so ordering,
    /// attribution and locks are one model for everyone.  Sharing over the
    /// network (Phase 3) adds the server in front of this same hub.
    lazy var linkHub: LinkHub = LinkHub(
        usb: usb,
        policy: LinkPolicy.bundled ?? LinkPolicy.empty,
        auth: LinkAuthStore(storeURL: LinkAuthStore.defaultURL()))

    /// The transport the whole UI drives.  It routes through the hub as the
    /// local session, and mirrors USBDevice's connection and device-list state
    /// so the picker and status behave exactly as before.
    /// The DSPi Link network server.  Built lazily and left stopped; the
    /// Networking settings UI calls start/stop.  It fronts the same hub the
    /// local UI uses, so remote clients are ordinary sessions on it.
    lazy var linkServer: LinkServer = LinkServer(hub: linkHub, auth: linkHub.auth,
                                                 policy: LinkPolicy.bundled ?? LinkPolicy.empty)

    /// The network-sharing coordinator: server, DNS-SD advertisement, pairing,
    /// clients and power assertions.  The Networking settings page drives it.
    @MainActor lazy var linkService: LinkService = LinkService(
        hub: linkHub, auth: linkHub.auth, server: linkServer)

    /// The local device, driven as session 1 on the hub.
    lazy var localTransport: HubTransport = HubTransport(hub: linkHub, usb: usb)

    /// The transport the whole UI drives: local USB devices and devices shared
    /// by other hubs on the network in one list, with selection routed to
    /// whichever owns the device.  The view model never learns which.
    lazy var transport: CompositeTransport = {
        let composite = CompositeTransport(
            local: localTransport,
            tokens: LinkTokenStore(),
            clientName: Host.current().localizedName ?? "DSPi Console",
            makeClient: { LinkClient() })
        composite.pairingPrompt = { request, reply in
            MainActor.assumeIsolated { PairingPrompt.ask(request, reply: reply) }
        }
        return composite
    }()

    /// Console as a client: the hub browser and the "look for hubs" preference,
    /// feeding the composite so shared devices reach the device picker.
    @MainActor lazy var linkClientCoordinator: LinkClientCoordinator =
        LinkClientCoordinator(composite: transport,
                              ownHubID: linkHub.auth.hubID.uuidString.lowercased())

    lazy var viewModel: DSPViewModel = DSPViewModel(transport: transport)

    /// Wi-Fi device links (Documentation/wifi_device_support_plan.md).  Built
    /// lazily and left stopped: nothing sends a datagram until `startWiFiLinks`.
    lazy var wifiTokens = WiFiTokenStore()
    lazy var wifiRecords = WiFiDeviceRecords()
    lazy var wifiLinks = WiFiLinkCoordinator(records: wifiRecords, tokens: wifiTokens)
    @MainActor lazy var wifiDiscovery = WiFiDiscovery()
    @MainActor lazy var linkStatusFeeder = DeviceLinkStatusFeeder(status: linkStatus, transport: transport, hub: linkHub)

    /// One radio settings model pair for the Wireless and Inputs pages, so a
    /// change made on either shows on the other.
    lazy var wifiAdoption = WiFiAdoption(transport: transport, isLocalUSB: WirelessSettingsTab.isLocalUSB)
    lazy var wirelessSwitches: WirelessSwitches = {
        let switches = WirelessSwitches(transport: transport, canWrite: WirelessSettingsTab.isLocalUSB)
        switches.follow(wifiAdoption)
        // The source picker offers Bluetooth only while its stored switch is on.
        bluetoothSourceSync = switches.$bluetooth.compactMap { $0?.sink }
            .sink { [weak self] on in
                guard let vm = self?.viewModel, vm.bluetoothInputEnabled != on else { return }
                vm.bluetoothInputEnabled = on
            }
        return switches
    }()
    private var bluetoothSourceSync: AnyCancellable?

    /// The path to the selected device, for the status row and for disabling
    /// wired-only controls.  Fed by the transports.
    let linkStatus = DeviceLinkStatus()

    /// Discovery plus failover for adopted devices and devices in open mode.
    /// Nothing goes on the network for Wi-Fi until a device has been adopted
    /// on this Mac or the user has turned on Find Hubs Automatically
    /// (Settings > Networking), which also lists open-mode DSPi units.
    @MainActor func startWiFiLinks() {
        guard !USBDevice.hardwareDisabled, wifiDiscoveryWanted, !wifiDiscovery.isRunning else { return }
        wifiDiscovery.knownAddresses = wifiRecords.all.compactMap { record in
            record.lastHost.map { WiFiAddress(host: $0, port: record.port) }
        }
        wifiLinks.follow(wifiDiscovery)
        linkHub.wifiLinks = wifiLinks
        wifiDiscovery.start()
    }

    @MainActor var wifiDiscoveryWanted: Bool {
        !wifiRecords.all.isEmpty || linkClientCoordinator.lookForHubs
    }

    /// Start discovery now if wanted, and again or stop when Find Hubs
    /// Automatically changes.  A held device stays attached when it stops.
    @MainActor func followWiFiDiscoveryRule() {
        startWiFiLinks()
        wifiDiscoveryRule = linkClientCoordinator.$lookForHubs.dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.wifiDiscoveryWanted { self.startWiFiLinks() } else { self.wifiDiscovery.stop() }
                }
            }
    }
    private var wifiDiscoveryRule: AnyCancellable?

    /// Call after an adoption, a token change or a forget: starts the Wi-Fi
    /// links on the first adoption and refreshes which devices they cover.
    @MainActor func wifiAdoptionChanged() {
        wifiLinks.recordsChanged()
        startWiFiLinks()
    }

    /// Decodes the device notification stream (from the transport) for the
    /// Interrupt Monitor window and the typed-event handlers.
    lazy var interruptMonitor: InterruptMonitor = InterruptMonitor(transport: transport)

    private init() {}
}

// MARK: - App Settings
/// The two ways a page can draw its live spectrum, switched on and off
/// independently.  Both show the same channels, and the engine merges their
/// requests into one device configuration, so showing both costs the device
/// nothing extra.  The dashboard and the channel pages each keep their own pair.
enum RtaSpectrumView {
    /// Behind the response curves, on the analyser's own dBFS scale.
    case graph
    /// A card of third-octave bars above the page's content.
    case bars
}

class AppSettings: ObservableObject {
    static let shared = AppSettings()

    // Appearance
    @AppStorage("showGraphGlow") var showGraphGlow: Bool = true

    // Graphing
    @AppStorage("graphLineWidth") var graphLineWidth: Double = 2.0
    @AppStorage("graphAnimationSpeed") var graphAnimationSpeed: Double = 0.2
    @AppStorage("showPhase") var showPhase: Bool = false
    @AppStorage("phaseUnwrapped") var phaseUnwrapped: Bool = false

    // Scale & Labels
    @AppStorage("showFrequencyLabels") var showFrequencyLabels: Bool = true
    @AppStorage("showDBLabels") var showDBLabels: Bool = true
    /// Readouts beside the pointer on empty graph while editing bands.
    @AppStorage("showFrequencyReadout") var showFrequencyReadout: Bool = true
    @AppStorage("showLevelReadout") var showLevelReadout: Bool = true
    @AppStorage("showFrequencyGrid") var showFrequencyGrid: Bool = true
    @AppStorage("showDBGrid") var showDBGrid: Bool = true
    /// Scales every grid line on the response graph, the 0 dB line included;
    /// 1 is the original look, 0 hides them, 2 doubles them.
    @AppStorage("graphGridOpacity") var graphGridOpacity: Double = 0.5
    @AppStorage("graphDBRange") var graphDBRange: Double = 50.0
    @AppStorage("graphDBCenter") var graphDBCenter: Double = 0.0
    @AppStorage("graphHeight") var graphHeight: Double = 250.0
    @AppStorage("graphMinFreq") var graphMinFreq: Double = 15.0
    @AppStorage("graphMaxFreq") var graphMaxFreq: Double = 20000.0

    // Dashboard
    /// Filter-list cards per row on the dashboard: 0 fits as many as the
    /// window's width allows, 1 to 3 fixes the count.
    @AppStorage("dashboardCardsPerRow") var dashboardCardsPerRow: Int = 0

    // Pop-out Graph
    @AppStorage("popoutGraphFollowsSelection") var popoutGraphFollowsSelection: Bool = true

    // Advanced
    @AppStorage("showDebugInfo") var showDebugInfo: Bool = false

    // Spectrum analyser (RTA / FFT).  The three device-side options are kept
    // here rather than on the device because the analyser is transient: the
    // firmware forgets them at every power cycle, so the Console is the only
    // place they can live.  See `AppSettings.rtaOptions`.
    /// Where each page draws its spectrum.  Read through `rtaShows`.
    @AppStorage("rtaDashboardShowGraph") var rtaDashboardShowGraph: Bool = true
    @AppStorage("rtaDashboardShowBars") var rtaDashboardShowBars: Bool = false
    @AppStorage("rtaChannelShowGraph") var rtaChannelShowGraph: Bool = true
    @AppStorage("rtaChannelShowBars") var rtaChannelShowBars: Bool = false
    /// The dashboard's channels as `RtaChannelSelection.storageKey`, or empty
    /// for the default.  Resolve it through `DSPViewModel.dashboardRtaSelection`,
    /// which falls back when no stored channel is live on this device.  The key
    /// is the old single "Dashboard FFT" channel's, whose values still parse.
    @AppStorage("rtaDashboardSource") var rtaDashboardSelectionKey: String = ""
    /// The dashboard's selection on the side not showing, in the same form, or
    /// empty when that side has never been used.
    @AppStorage("rtaDashboardOtherSide") var rtaDashboardOtherSideKey: String = ""
    /// The most columns the bar strip lays its channels out in, chosen with
    /// the buttons on the strip itself.  1 to 4.
    @AppStorage("rtaBarColumns") var rtaBarColumns: Int = 2
    /// Height of a bar strip cell with one channel selected, in points, set by
    /// dragging the strip's bottom edge.  Cells with several channels use
    /// three quarters of it.
    @AppStorage("rtaBarHeight") var rtaBarHeight: Double = 96
    /// Whether a channel page opens with its own channel's spectrum showing.
    /// Cleared by hiding the spectrum on a channel page, set by checking one.
    @AppStorage("rtaChannelPagesShowSpectrum") var rtaChannelPagesShowSpectrum: Bool = true
    /// How present the fill in the graph is, 0.3 to 1.  Low values leave it as
    /// a hint behind the curves; high values make it the loudest thing there.
    @AppStorage("rtaGraphOpacity") var rtaGraphOpacity: Double = 1.0
    @AppStorage("rtaFloorDB") var rtaFloorDB: Double = -90.0
    @AppStorage("rtaCeilingDB") var rtaCeilingDB: Double = 6.0
    @AppStorage("rtaShowPeakHold") var rtaShowPeakHold: Bool = true
    /// How much of the gap between device frames to interpolate across, as a
    /// fraction of the channel rotation interval.  0 draws the numbers as they
    /// arrive, which steps visibly once more than a couple of channels share
    /// the rotation.
    @AppStorage("rtaSmoothingOn") var rtaSmoothingOn: Bool = true
    /// The smoothing amount the views use: what was once the Light setting when
    /// on.  Heavier settings made the spectrum lag the audio more than they helped.
    var rtaSmoothing: Double { rtaSmoothingOn ? 0.35 : 0 }
    @AppStorage("rtaFftOrder") var rtaFftOrder: Int = 10
    @AppStorage("rtaAvgMs") var rtaAvgMs: Int = 300
    @AppStorage("rtaPeakDecayDBs") var rtaPeakDecayDBs: Int = 12

    /// Whether a page draws its spectrum in `view`: the dashboard's switches
    /// when no channel is being edited, the channel pages' otherwise.
    func rtaShows(_ view: RtaSpectrumView, onDashboard: Bool) -> Bool {
        switch (view, onDashboard) {
        case (.graph, true):  return rtaDashboardShowGraph
        case (.bars, true):   return rtaDashboardShowBars
        case (.graph, false): return rtaChannelShowGraph
        case (.bars, false):  return rtaChannelShowBars
        }
    }

    func setRtaShows(_ view: RtaSpectrumView, onDashboard: Bool, _ on: Bool) {
        switch (view, onDashboard) {
        case (.graph, true):  rtaDashboardShowGraph = on
        case (.bars, true):   rtaDashboardShowBars = on
        case (.graph, false): rtaChannelShowGraph = on
        case (.bars, false):  rtaChannelShowBars = on
        }
    }

    /// The device-side half of the analyser settings, in the shape the engine
    /// pushes over the wire.  Clamped on the way out so a preference carried
    /// over from another platform, or from a build with a larger ceiling, can
    /// never become a STALLed configuration.
    var rtaOptions: RtaOptions {
        RtaOptions(
            fftOrder: UInt8(clamping: min(max(rtaFftOrder, RTA_ORDER_MIN), RTA_ORDER_MAX)),
            avgMs: UInt16(clamping: rtaAvgMs),
            peakDecayDBs: UInt8(clamping: rtaPeakDecayDBs))
    }

    // Sidebar volume slider mode — "auto" (host on USB / user on SPDIF/I2S)
    // or "master" (drives master volume directly with a red track tint).
    // String-backed because @AppStorage doesn't support raw enums.
    @AppStorage("sidebarVolumeMode") var sidebarVolumeMode: String = "auto"

    private init() {
        // The spectrum used to have a channel-page strip and nothing else.
        // On the first run with a placement to choose, carry that preference
        // over: someone who had the strip switched off is left with nothing
        // drawn rather than having the graph overlay appear unasked.
        let defaults = UserDefaults.standard
        if defaults.string(forKey: "rtaSpectrumPlacement") == nil {
            let hadStrip = defaults.object(forKey: "rtaShowOnChannelPages") as? Bool ?? true
            // The retired "off" placement is spelled as a string; the last
            // block below turns it into an empty selection.
            defaults.set(hadStrip ? "graph" : "off",
                         forKey: "rtaSpectrumPlacement")
        }
        // The dashboard used to follow the channel-page placement for its graph
        // and carry a grid of per-output thumbnails behind its own toggle.  Keep
        // whichever picture the user was seeing there.
        if defaults.string(forKey: "rtaDashboardSpectrumPlacement") == nil {
            let channel = defaults.string(forKey: "rtaSpectrumPlacement") ?? "graph"
            let hadThumbnails = defaults.object(forKey: "rtaShowOnDashboard") as? Bool ?? true
            let dashboard = channel == "graph" ? channel : (hadThumbnails ? "strip" : "off")
            defaults.set(dashboard, forKey: "rtaDashboardSpectrumPlacement")
            defaults.removeObject(forKey: "rtaShowOnDashboard")
        }
        // Hiding the spectrum moved out of the placements and into the graph's
        // gear menu, where it is an empty channel selection.  Carry an "off"
        // over as exactly that, so nothing appears unasked.
        if defaults.string(forKey: "rtaDashboardSpectrumPlacement") == "off" {
            defaults.set(RtaChannelSelection.none.storageKey, forKey: "rtaDashboardSource")
            defaults.set("graph", forKey: "rtaDashboardSpectrumPlacement")
        }
        if defaults.string(forKey: "rtaSpectrumPlacement") == "off" {
            defaults.set(false, forKey: "rtaChannelPagesShowSpectrum")
            defaults.set("graph", forKey: "rtaSpectrumPlacement")
        }
        // The graph-or-strip placement became two independent switches.  The
        // old keys stay behind so the blocks above never re-run; the switches'
        // own presence is what marks this as done.
        for (placementKey, graphKey, barsKey) in [
            ("rtaDashboardSpectrumPlacement", "rtaDashboardShowGraph", "rtaDashboardShowBars"),
            ("rtaSpectrumPlacement", "rtaChannelShowGraph", "rtaChannelShowBars"),
        ] where defaults.object(forKey: graphKey) == nil {
            let strip = defaults.string(forKey: placementKey) == "strip"
            defaults.set(!strip, forKey: graphKey)
            defaults.set(strip, forKey: barsKey)
        }
        // Smoothing went from Off/Light/Medium/Heavy to a switch.  Any of the
        // three amounts means the user wanted it on.
        if defaults.object(forKey: "rtaSmoothingOn") == nil,
           let amount = defaults.object(forKey: "rtaSmoothing") as? Double {
            defaults.set(amount > 0, forKey: "rtaSmoothingOn")
            defaults.removeObject(forKey: "rtaSmoothing")
        }
        // The grid opacity default dropped from 100 % to 50 %.  Clear a value
        // saved before then, once, so every grid starts from the new default.
        if !defaults.bool(forKey: "graphGridOpacityReset") {
            defaults.removeObject(forKey: "graphGridOpacity")
            defaults.set(true, forKey: "graphGridOpacityReset")
        }
    }
}

// MARK: - Settings View

/// One selectable page in the Settings sidebar. Carries its own title, SF
/// Symbol, and tint so the sidebar row and the detail navigation title stay in
/// sync from a single source of truth.
private enum SettingsCategory: String, CaseIterable, Identifiable, Hashable {
    case general, softwareUpdate, graphing, spectrum, advanced, networking
    case overview
    case globalParams, outputAssignment, i2sConfig, spdifInput, controlInterfaces, wireless, controlSurfaces
    case channelGroups, macros, auxOutputs

    var id: Self { self }

    var title: String {
        switch self {
        case .overview:         return "Overview"
        case .general:          return "About"
        case .softwareUpdate:   return "Software Update"
        case .graphing:         return "Graphing"
        case .spectrum:         return "Spectrum Analyser"
        case .advanced:         return "Advanced"
        case .networking:       return "Networking"
        case .globalParams:     return "Global Parameters"
        case .outputAssignment: return "Outputs"
        case .i2sConfig:        return "I2S Configuration"
        case .spdifInput:       return "Inputs"
        case .controlInterfaces: return "Control Interfaces"
        case .wireless:         return "Wireless"
        case .controlSurfaces:  return "Control Surfaces"
        case .channelGroups:    return "Channel Groups"
        case .macros:           return "Macros"
        case .auxOutputs:       return "Auxiliary Outputs"
        }
    }

    var icon: String {
        switch self {
        case .overview:         return "cpu.fill"
        case .general:          return "gear"
        case .softwareUpdate:   return "arrow.down.circle"
        case .graphing:         return "waveform.path.ecg"
        case .spectrum:         return "waveform.and.magnifyingglass"
        case .advanced:         return "gearshape.2"
        case .networking:       return "network"
        case .globalParams:     return "externaldrive"
        case .outputAssignment: return "cable.connector"
        case .i2sConfig:        return "waveform.path"
        case .spdifInput:       return "arrow.down.to.line"
        case .controlInterfaces: return "cpu"
        case .wireless:         return "wifi"
        case .controlSurfaces:  return "dial.medium"
        case .channelGroups:    return "rectangle.3.group"
        case .macros:           return "list.number"
        case .auxOutputs:       return "power"
        }
    }

    /// Icon-badge tint.  Colour carries meaning here rather than decorating:
    /// a page that assigns GPIOs wears the colour those pins wear on the
    /// Overview map, so the badge and the chip agree; the Control pages share
    /// one orchid family because they are one group; and a page that claims no
    /// pin stays a quiet neutral so the coloured rows stand for something.
    ///
    /// Every step sits in the band that carries a white glyph at 4.5:1 and
    /// still clears 3:1 on a dark window (OKLCH L 0.52-0.57, chroma <= 0.125),
    /// so the sidebar holds up in both appearances.
    var tint: Color {
        switch self {
        // Neutral: these pages assign no GPIO.
        case .overview:         return Color(red: 0.384, green: 0.439, blue: 0.502)  // #627080 steel
        case .general:          return Color(red: 0.392, green: 0.412, blue: 0.443)  // #646971 slate
        case .softwareUpdate:   return Color(red: 0.365, green: 0.416, blue: 0.478)  // #5d6a7a slate blue
        case .advanced:         return Color(red: 0.447, green: 0.471, blue: 0.502)  // #727880 slate light
        case .graphing:         return Color(red: 0.345, green: 0.478, blue: 0.537)  // #587a89 steel cyan
        case .networking:       return Color(red: 0.290, green: 0.455, blue: 0.600)  // #4a7499 network blue
        case .spectrum:         return Color(red: 0.298, green: 0.502, blue: 0.541)  // #4c808a steel cyan light
        // Pin-owning pages, matched to their role on the Overview map.
        case .spdifInput:       return Color(red: 0.016, green: 0.522, blue: 0.435)  // #04856f input teal
        case .outputAssignment: return Color(red: 0.008, green: 0.471, blue: 0.780)  // #0278c7 output blue
        case .i2sConfig:        return Color(red: 0.729, green: 0.220, blue: 0.133)  // #ba3822 clock brick
        case .globalParams:     return Color(red: 0.502, green: 0.467, blue: 0.004)  // #807701 utility olive
        // The Control group: one orchid family, a step apart so adjacent rows
        // stay tellable without breaking the family.
        case .controlSurfaces:  return Color(red: 0.514, green: 0.329, blue: 0.627)  // #8354a0
        case .controlInterfaces: return Color(red: 0.561, green: 0.376, blue: 0.678) // #8f60ad
        case .wireless:         return Color(red: 0.494, green: 0.384, blue: 0.659)  // #7e62a8
        case .channelGroups:    return Color(red: 0.424, green: 0.392, blue: 0.718)  // #6c64b7
        case .macros:           return Color(red: 0.620, green: 0.322, blue: 0.553)  // #9e528d
        case .auxOutputs:       return Color(red: 0.478, green: 0.353, blue: 0.675)  // #7a5aac
        }
    }

    /// Some hardware pages only apply to certain platforms/firmware. A page
    /// that isn't applicable is hidden from the sidebar entirely.
    func isAvailable(_ vm: DSPViewModel) -> Bool {
        switch self {
        case .i2sConfig:         return vm.platformName != "STM32H723"
        // A radio build keeps this page for its Bluetooth input even if the source probe failed.
        case .spdifInput:        return vm.inputSourceSupported || BluetoothInputSection.isSupported(vm)
        case .controlInterfaces: return vm.controlInterfacesSupported
        // Radio builds only: the board lists the RADIO page.
        case .wireless:          return vm.isDeviceConnected && vm.transport.implements(VC.RADIO.STATUS, set: false) == true
        // Shown while disconnected too (the page carries its own placeholder);
        // hidden only when a connected device lacks the feature.
        case .controlSurfaces:   return vm.controlSurfacesSupported || !vm.isDeviceConnected
        // Groups and macros arrived with caps v9; the counts come from the caps
        // header, so a pre-v9 device reports zero and the pages stay hidden.
        case .channelGroups:     return vm.csGroupsSupported
        case .macros:            return vm.csMacrosSupported
        // Auxiliary outputs are the caps v18 component types; a device without
        // them in its type table has nothing for this page to add.
        case .auxOutputs:        return vm.csAuxSupported
        default:                 return true
        }
    }

    /// Non-collapsible sidebar groups, in display order.
    static let groups: [(title: String, items: [SettingsCategory])] = [
        ("Application", [.general, .softwareUpdate, .advanced, .networking]),
        ("Display",     [.graphing, .spectrum]),
        // Overview leads the group: it is the read-only summary of what every
        // page below it has claimed.
        ("System",      [.overview, .spdifInput, .outputAssignment, .i2sConfig, .globalParams]),
        // Everything the user drives the device *with*: the panel they wire, the
        // bus an external MCU talks over, and the two shared resources both of
        // those reference.  Groups and macros are referenced by many controls
        // rather than owned by one, which is why they are peers here and not
        // nested inside the Control Surfaces page.
        ("Control",     [.controlSurfaces, .controlInterfaces, .wireless, .channelGroups, .macros, .auxOutputs]),
    ]
}

/// The caption that heads a section whose writes the device refuses over Wi-Fi.
struct WiredOnlyCaption: View {
    var body: some View {
        Label(DeviceLinkStatus.wiredOnlySectionCaption, systemImage: "cable.connector")
            .font(.caption)
            .foregroundColor(.secondary)
    }
}

/// A rounded, tinted icon badge with a white SF Symbol — the System-Settings
/// sidebar glyph.
private struct SettingsBadge: View {
    let systemImage: String
    let tint: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(tint.gradient)
            .frame(width: 15, height: 15)
            .overlay(
                Image(systemName: systemImage)
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.white)
            )
            .shadow(color: tint.opacity(0.35), radius: 1, y: 0.5)
    }
}

/// Reaches the hosting `NSWindow` to compact its title bar and drop the title
/// text. SwiftUI's `.windowToolbarStyle` scene modifier is ignored by the
/// `Settings` scene, so we set `toolbarStyle` on the window directly.
///
/// Configuration happens in `viewDidMoveToWindow` — i.e. synchronously, before
/// the window's first paint — rather than an async dispatch from
/// `updateNSView`, which would run after the window is already on screen in its
/// default `.expanded` style and produce a visible "tall title bar" flash.
private struct SettingsWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ConfiguratorView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ConfiguratorView)?.applyConfig()
    }

    private final class ConfiguratorView: NSView {
        /// Initial window content size. Width matches the two column widths
        /// (sidebar 215 + detail 450); change these together. Height matches the
        /// split view's `idealHeight`.
        private static let initialContentSize = NSSize(width: 665, height: 580)

        private var didSetInitialFrame = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyConfig()
            applyInitialFrameIfNeeded()
        }

        func applyConfig() {
            guard let window = window else { return }
            window.toolbarStyle = .unifiedCompact
            window.titleVisibility = .hidden   // no "DSPi Console Settings" text
            // Leave the title bar opaque and the SwiftUI toolbar background
            // automatic: AppKit then blends the bar with the page at rest and
            // adds its own material and separator once a page scrolls under it,
            // as System Settings does. A transparent title bar disables that.
            // Now that Settings is a plain `Window` scene (not a `Settings`
            // scene), pin a stable identifier so open/close tracking can find it
            // deterministically, and opt out of state restoration so it doesn't
            // reopen on launch the way the old `Settings` scene never did.
            window.identifier = NSUserInterfaceItemIdentifier("dspiSettings")
            window.isRestorable = false
        }

        /// SwiftUI persists a `Window` scene's frame across launches (keyed to
        /// the scene id). That saved frame overrides the content's ideal width,
        /// so adjusting the column widths otherwise has no effect on the opening
        /// size. Opt out of that persistence and pin the initial size ourselves,
        /// once per window instance. The window stays freely resizable; the size
        /// just isn't remembered across reopens (matching the old Settings scene,
        /// which was always content-sized).
        private func applyInitialFrameIfNeeded() {
            guard !didSetInitialFrame, let window = window else { return }
            didSetInitialFrame = true
            window.setFrameAutosaveName("")   // stop restoring/persisting the frame
            window.setContentSize(Self.initialContentSize)
            window.center()
        }
    }
}

/// Cross-page navigation signal for Settings — lets one page deep-link to a
/// specific control on another (e.g. the persistence notice jumping to the
/// Output Configuration option on the Global Parameters page).
final class SettingsNavigator: ObservableObject {
    static let shared = SettingsNavigator()
    /// Set to the `.id` of the control to scroll to once its page appears.
    @Published var scrollTarget: String?
    private init() {}
}

struct SettingsView: View {
    @ObservedObject private var vm = AppState.shared.viewModel
    @ObservedObject private var saveCoordinator = SettingsSaveCoordinator.shared
    /// Persisted so the window reopens on the page you left it on.
    @AppStorage("settingsSelectedTab") private var selection: SettingsCategory = .general

    // Visited-page history powering the toolbar's back/forward buttons, à la
    // macOS System Settings. `selection` remains the source of truth for what's
    // shown; this just records the trail through it.
    @State private var history: [SettingsCategory] = []
    @State private var historyIndex = 0
    /// Set while back/forward is driving `selection` so the resulting change
    /// isn't recorded as a brand-new history entry (which would defeat forward).
    @State private var navigatingViaHistory = false

    private var canGoBack: Bool { historyIndex > 0 }
    private var canGoForward: Bool { historyIndex < history.count - 1 }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(SettingsCategory.groups, id: \.title) { group in
                    let items = group.items.filter { $0.isAvailable(vm) }
                    if !items.isEmpty {
                        Section(group.title) {
                            ForEach(items) { category in
                                HStack(spacing: 6) {
                                    SettingsBadge(systemImage: category.icon, tint: category.tint)
                                    Text(category.title)
                                }
                                .tag(category)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            // A firm minimum so the sidebar never starts narrow enough to
            // truncate the longest labels ("Control Interfaces", "Global
            // Parameters", "I2S Configuration"); `ideal` fixes the initial width.
            .navigationSplitViewColumnWidth(min: 215, ideal: 215)
            // Must be on the sidebar content (not the split view) to take effect.
            .toolbar(removing: .sidebarToggle)
        } detail: {
            detailContent
                // Shared save bar - appears on whatever page you're on while
                // there are pending changes (global draft and/or live
                // output-config edits not yet flashed).
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if saveCoordinator.hasPendingChanges {
                        SettingsSaveBar()
                            .transition(.move(edge: .bottom))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: saveCoordinator.hasPendingChanges)
                // Size the detail COLUMN (not just its content). NavigationSplitView's
                // detail column has a large default minimum width; `.frame` only
                // shrinks the content inside it, leaving the column - and thus the
                // window - wide. The `min`/`ideal` pin the initial (narrow) width
                // while leaving the column free to grow when the user resizes the
                // now-resizable window, so it fills instead of leaving a gap.
                .navigationSplitViewColumnWidth(min: 450, ideal: 450)
                // Empty title suppresses the window's default "DSPi Console Settings"
                // text. The page name is shown by our custom toolbar item below.
                .navigationTitle("")
                // Back/forward + current page name, integrated into the title bar
                // like macOS System Settings.
                .toolbar {
                    ToolbarItemGroup(placement: .navigation) {
                        Button(action: goBack) {
                            Image(systemName: "chevron.backward")
                        }
                        .disabled(!canGoBack)
                        .help("Back")

                        Button(action: goForward) {
                            Image(systemName: "chevron.forward")
                        }
                        .disabled(!canGoForward)
                        .help("Forward")

                        Text(selection.title)
                            .font(.headline)
                    }
                }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minHeight: 480, idealHeight: 580)
        // The `Settings` scene ignores `.windowToolbarStyle`, so set the
        // NSWindow's toolbar style directly: `.expanded` (the default) stacks
        // the title bar above the toolbar, doubling its height; `.unifiedCompact`
        // collapses them into one short row.
        .background(SettingsWindowConfigurator())
        .onAppear {
            ensureSelectionAvailable()
            if history.isEmpty {
                history = [selection]
                historyIndex = 0
            }
        }
        // Keep the selection valid as devices come and go — a page that the
        // current hardware doesn't support disappears from the sidebar, so
        // fall back to General rather than leaving a blank detail pane.
        .onChange(of: vm.isDeviceConnected) { _ in ensureSelectionAvailable() }
        .onChange(of: selection) { newValue in
            if navigatingViaHistory {
                navigatingViaHistory = false
                return
            }
            // A fresh navigation: drop any forward entries, then append.
            if historyIndex < history.count - 1 {
                history.removeSubrange((historyIndex + 1)...)
            }
            history.append(newValue)
            historyIndex = history.count - 1
        }
    }

    private func goBack() {
        guard canGoBack else { return }
        historyIndex -= 1
        navigatingViaHistory = true
        selection = history[historyIndex]
    }

    private func goForward() {
        guard canGoForward else { return }
        historyIndex += 1
        navigatingViaHistory = true
        selection = history[historyIndex]
    }

    private func ensureSelectionAvailable() {
        if !selection.isAvailable(vm) { selection = .general }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selection {
        case .overview:         PinOverviewTab()
        case .general:          GeneralSettingsTab()
        case .softwareUpdate:   SoftwareUpdateSettingsTab()
        case .graphing:         GraphingSettingsTab()
        case .spectrum:         SpectrumSettingsTab()
        case .advanced:         AdvancedSettingsTab()
        case .networking:       NetworkingSettingsTab()
        case .globalParams:     GlobalSettingsTab()
        // Several specialist subsystems are settings pages rather than
        // windows, so their first-open card rides on the page.
        case .outputAssignment: HardwareSettingsTab(section: .outputs)
                                    .onboardingHint("adat")
        case .i2sConfig:        HardwareSettingsTab(section: .i2s)
        case .spdifInput:       HardwareSettingsTab(section: .spdif)
                                    .onboardingHint("i2s-input")
        case .controlInterfaces: ControlInterfacesSettingsTab()
                                    .onboardingHint("control-interfaces")
        case .wireless:         WirelessSettingsTab()
        case .controlSurfaces:  ControlSurfacesSettingsTab(section: .controls)
                                    .onboardingHint("control-surfaces")
        case .channelGroups:    ControlSurfacesSettingsTab(section: .groups)
                                    .onboardingHint("channel-groups")
        case .macros:           ControlSurfacesSettingsTab(section: .macros)
                                    .onboardingHint("macros")
        case .auxOutputs:       ControlSurfacesSettingsTab(section: .aux)
                                    .onboardingHint("aux-outputs")
        }
    }
}

// MARK: - Pin Overview Tab

/// A read-only map of every GPIO the device is currently holding.
///
/// Rows come from the device's own claim list (SYS.PIN_CLAIMS), the same
/// source the pin pickers' owner labels use, so this page cannot disagree with
/// what a picker will let you choose.
///
/// A function holds its pins only while it is in use.  The stored pin of a
/// function that is switched off holds nothing; those are listed apart, muted,
/// so a clash waiting for the moment it is switched on can be seen.
struct PinOverviewTab: View {
    @ObservedObject private var vm = AppState.shared.viewModel

    /// Every GPIO the board has that some function can use.
    private var gpios: [UInt8] { vm.pinMap.snapshot.state?.gpios ?? [] }

    /// Claims of one kind as rows, one per pin; several owners of one pin
    /// (shared buttons, the ADAT loopback) are joined.
    private func rows(active: Bool) -> [PinAssignment] {
        var byPin: [UInt8: PinAssignment] = [:]
        for claim in vm.pinMap.snapshot.claims where claim.active == active {
            let name = vm.ownerName(claim)
            let role = claim.function?.role ?? .utility
            if let row = byPin[claim.gpio] {
                if !row.label.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).contains(name) {
                    byPin[claim.gpio] = PinAssignment(pin: claim.gpio, label: row.label + ", " + name, role: row.role)
                }
            } else {
                byPin[claim.gpio] = PinAssignment(pin: claim.gpio, label: name, role: role)
            }
        }
        return byPin.values.sorted { $0.pin < $1.pin }
    }

    /// Every claimed pin, in pin order.
    private var assignments: [PinAssignment] { rows(active: true) }

    /// Valid GPIOs with nothing on them.
    private var freePins: [UInt8] {
        let taken = Set(assignments.map(\.pin))
        return gpios.filter { !taken.contains($0) }
    }

    /// Claimed pins bucketed by role, empty roles dropped, each list in pin order.
    private var grouped: [(role: PinRole, rows: [PinAssignment])] {
        let byRole = Dictionary(grouping: assignments, by: \.role)
        return byRole.keys.sorted().map { ($0, byRole[$0]!.sorted { $0.pin < $1.pin }) }
    }

    var body: some View {
        Form {
            if !vm.isDeviceConnected {
                disconnectedSection
            } else if let reason = vm.pinMapUnavailableReason {
                Section {
                    Text(reason)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
            } else if assignments.isEmpty {
                Section {
                    Text("No GPIOs are currently claimed.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
            } else {
                summarySection
                ForEach(grouped, id: \.role) { group in
                    Section(roleTitle(group.role)) {
                        LazyVGrid(columns: Self.assignmentColumns, alignment: .leading, spacing: 5) {
                            ForEach(group.rows, id: \.pin) { row in
                                assignmentCell(row)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                }
                let stored = rows(active: false)
                if !stored.isEmpty {
                    Section {
                        LazyVGrid(columns: Self.assignmentColumns, alignment: .leading, spacing: 5) {
                            ForEach(stored, id: \.pin) { row in
                                assignmentCell(row, stored: true)
                            }
                        }
                        .padding(.vertical, 1)
                    } header: {
                        Text("Stored, Not in Use")
                    } footer: {
                        Text("Pins kept for functions that are switched off. They hold nothing until the function is switched on.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .watchesPinMap(vm)
    }

    // MARK: Rows

    /// Two columns of assignments per role.  The detail pane is fixed-width, so
    /// the count is fixed too rather than adaptive: an adaptive grid re-decides
    /// its columns from the width it is offered and settles a frame late.
    private static let assignmentColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 2)

    /// One pin: a role-tinted monospaced GPIO chip and the owning feature.  The
    /// chip is fixed-width so names line up down both columns.  No role glyph
    /// here - the section header names the role and the chip is already
    /// coloured by it, so a third indicator would just cost width.
    private func assignmentCell(_ row: PinAssignment, stored: Bool = false) -> some View {
        HStack(spacing: 7) {
            Text("GP\(row.pin)")
                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                .foregroundStyle(stored ? Color.secondary : Color.white)
                .frame(width: 34)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(stored ? Color.secondary.opacity(0.12).gradient : roleTint(row.role).gradient)
                )
            Text(row.label)
                .font(.caption)
                .foregroundColor(stored ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(row.label)
            Spacer(minLength: 0)
        }
    }

    /// The whole header at a glance: every valid GPIO in pin order, tinted by
    /// what holds it and muted where free.
    ///
    /// A bare list of free pin numbers answers "how many are left" but not
    /// "where", and where is what matters: the clock pairs claim `pin` and
    /// `pin + 1` together, so two free GPIOs are only useful to them if they
    /// are adjacent.  Laying the map out in pin order shows that directly.
    private var summarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Image(systemName: "cpu")
                        .font(.system(size: 15))
                        .foregroundColor(.accentColor)
                    Text("\(assignments.count) of \(gpios.count) GPIOs in use")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text(freePins.isEmpty ? "none free" : "\(freePins.count) free")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                let claims = claimsByPin(assignments)
                LazyVGrid(columns: Self.mapColumns, alignment: .leading, spacing: 4) {
                    ForEach(gpios, id: \.self) { pin in
                        mapChip(pin, claim: claims[pin])
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    /// Fixed column count for the map, like the assignment grid: the detail
    /// pane is a known width, and an adaptive grid settles a frame late.
    private static let mapColumns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 9)

    /// One GPIO in the map.  Claimed pins carry their role's tint and name the
    /// owner on hover; free pins are a muted outline of the same shape, so the
    /// eye reads occupancy as colour rather than having to parse numbers.
    private func mapChip(_ pin: UInt8, claim: PinAssignment?) -> some View {
        Text("\(pin)")
            .font(.system(.caption2, design: .monospaced).weight(claim == nil ? .regular : .semibold))
            .foregroundStyle(claim == nil ? Color.secondary : Color.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(claim.map { roleTint($0.role).gradient }
                          ?? Color.secondary.opacity(0.12).gradient)
            )
            .help(claim?.label ?? "GP\(pin) - available")
    }

    /// Claims keyed by pin.  Built once per render by the caller and handed to
    /// each chip, rather than rebuilt inside `mapChip` for every chip.
    private func claimsByPin(_ rows: [PinAssignment]) -> [UInt8: PinAssignment] {
        Dictionary(uniqueKeysWithValues: rows.map { ($0.pin, $0) })
    }

    @ViewBuilder
    private var disconnectedSection: some View {
        Section {
            VStack(spacing: 10) {
                Image(systemName: "cable.connector.slash")
                    .font(.system(size: 28))
                    .foregroundColor(.secondary)
                VStack(spacing: 3) {
                    Text("No Device Connected")
                        .font(.headline)
                    Text("Pin assignments live on the device. Connect a DSPi to see which GPIOs are in use.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        }
    }

    // MARK: Role presentation

    private func roleTitle(_ role: PinRole) -> String {
        switch role {
        case .output:  return "Outputs"
        case .clock:   return "Clocks"
        case .input:   return "Inputs"
        case .control: return "Control"
        case .utility: return "Other"
        }
    }

    /// One hue per role, and the same five the sidebar gives the pages that
    /// assign these pins - so a chip's colour points at where you change it.
    ///
    /// Chosen by construction rather than by eye: hues ~72 degrees apart, every
    /// step held inside the narrow lightness band (OKLCH L 0.53-0.56) where a
    /// fill both carries white text at 4.5:1 and still clears 3:1 against a
    /// dark window background.  Validated as a categorical set on both
    /// surfaces - worst adjacent pair ΔE 10.2 under deuteranopia, 26.0 with
    /// normal vision (OKLab x100).
    ///
    /// The role sections show one colour each, which is the case those numbers
    /// cover.  The map above mixes all five, where the tightest pairs are
    /// closer than the categorical floor: there the colour is a secondary cue
    /// and the reliable read is claimed (saturated) against free (grey).
    private func roleTint(_ role: PinRole) -> Color {
        switch role {
        case .output:  return Color(red: 0.008, green: 0.471, blue: 0.780)  // #0278c7 blue
        case .clock:   return Color(red: 0.729, green: 0.220, blue: 0.133)  // #ba3822 brick
        case .input:   return Color(red: 0.016, green: 0.522, blue: 0.435)  // #04856f teal
        case .control: return Color(red: 0.584, green: 0.263, blue: 0.655)  // #9543a7 orchid
        case .utility: return Color(red: 0.502, green: 0.467, blue: 0.004)  // #807701 olive
        }
    }
}

struct GeneralSettingsTab: View {
    /// App version string, read from the bundle (CFBundleShortVersionString,
    /// driven by MARKETING_VERSION) so it stays in sync with the build settings
    /// and the standard macOS About window.
    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    /// A support/social link with a brand-colored icon in a fixed-width slot
    /// (so all the labels line up) and normal light-gray label text.
    @ViewBuilder
    private func supportLink(_ title: String, _ url: String, icon: String, color: Color) -> some View {
        Link(destination: URL(string: url)!) {
            Label {
                Text(title)
                    // Explicit gray, not `.secondary` (which inherits the link's
                    // blue tint and renders faint blue).
                    .foregroundStyle(Color(white: 0.72))
            } icon: {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .frame(width: 24, alignment: .center)
            }
        }
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "speaker.wave.3.fill")
                        .font(.system(size: 32))
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("DSPi Console")
                            .font(.headline)
                        Text("USB Audio DSP Controller")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text("Version \(Self.appVersion)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text("Made with love by Weeb Labs")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 8)
            }

            Section {
                Text("DSPi Firmware and Console are free, open-source software that I develop in my spare time. Contributions of any kind - code, feedback, funding, or otherwise - are always immensely appreciated.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)

                supportLink("YouTube", "https://youtube.com/weeblabs",
                            icon: "play.rectangle.fill", color: .red)
                supportLink("GitHub", "https://github.com/weeblabs",
                            icon: "chevron.left.forwardslash.chevron.right", color: Color(white: 0.72))
                supportLink("Discord", "https://discord.gg/RCyqxAQ5xS",
                            icon: "bubble.left.and.bubble.right.fill", color: Color(red: 0.345, green: 0.396, blue: 0.949))
                supportLink("Patreon", "https://patreon.com/weeblabs",
                            icon: "heart.fill", color: .orange)
                supportLink("Ko-fi", "https://ko-fi.com/weeblabs",
                            icon: "cup.and.saucer.fill", color: Color(red: 0.443, green: 0.620, blue: 0.737))
            } header: {
                Label("Links & Support", systemImage: "heart.text.square")
            }
        }
        .formStyle(.grouped)
    }
}

/// Settings > Software Update: the running version, the result of the last
/// check, and the controls to check or install.  Driven by AppUpdateChecker.
struct SoftwareUpdateSettingsTab: View {
    @ObservedObject private var updates = AppUpdateChecker.shared
    @AppStorage(AppUpdateChecker.automaticKey) private var checkAutomatically = true
    @AppStorage(AppUpdateChecker.includeBetasKey) private var includeBetas = true

    private var replaceable: Bool { AppUpdateInstaller.canReplace(Bundle.main.bundleURL) }

    private var statusTitle: String {
        switch updates.installState {
        case .downloading:     return "Downloading update..."
        case .verifying:       return "Verifying update..."
        case .waitingForQuit:  return "Update ready"
        case .failed:          return "The update couldn't be installed"
        case .idle:            break
        }
        if updates.isChecking { return "Checking for updates..." }
        if let release = updates.available {
            return "DSPi Console \(release.version?.description ?? release.tagName) is available"
        }
        return updates.lastChecked == nil ? "Not checked yet" : "DSPi Console is up to date"
    }

    private var statusDetail: String? {
        switch updates.installState {
        case .waitingForQuit:      return "It will be installed when DSPi Console quits."
        case .failed(let message): return message
        default:                   break
        }
        let version = "Version \(updates.currentVersion?.description ?? GeneralSettingsTab.appVersion)"
        guard let date = updates.lastChecked, !updates.isChecking else { return version }
        return "\(version) - last checked \(date.formatted(.relative(presentation: .named)))"
    }

    private var statusIcon: (name: String, color: Color) {
        switch updates.installState {
        case .failed:                               return ("exclamationmark.triangle.fill", .orange)
        case .downloading, .verifying, .waitingForQuit: return ("arrow.down.circle.fill", .accentColor)
        case .idle:                                 break
        }
        if updates.available != nil { return ("arrow.down.circle.fill", .accentColor) }
        return ("checkmark.circle.fill", .green)
    }

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: statusIcon.name)
                        .font(.system(size: 28))
                        .foregroundStyle(statusIcon.color)
                        .frame(width: 32)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(statusTitle).font(.headline)
                        if let detail = statusDetail {
                            Text(detail)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if case .downloading(let fraction) = updates.installState {
                            ProgressView(value: fraction)
                        } else if case .verifying = updates.installState {
                            ProgressView().progressViewStyle(.linear)
                        }
                    }
                }
                .padding(.vertical, 6)

                HStack {
                    if let release = updates.available {
                        Button("Release Notes") { NSWorkspace.shared.open(release.htmlURL) }
                    }
                    Spacer()
                    if case .downloading = updates.installState {
                        Button("Cancel") { updates.cancelInstall() }
                    } else if let release = updates.available, updates.canInstall(release) {
                        Button("Install and Relaunch") { updates.install(release) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(updates.isInstalling)
                    }
                    Button("Check Now") { updates.checkInteractively() }
                        .disabled(updates.isChecking || updates.isInstalling)
                }
            } header: {
                Label("Status", systemImage: "arrow.down.circle")
            }

            Section {
                Toggle("Check for updates automatically", isOn: $checkAutomatically)
                Toggle("Include beta releases", isOn: $includeBetas)
                    .onChange(of: includeBetas) { _ in updates.includeBetasChanged() }
            } footer: {
                Text(replaceable
                     ? "DSPi Console checks GitHub for new releases at launch and once a day. Each release includes matching DSPi firmware, which the app offers to install when your device is connected. Betas bring new features first and may have rough edges."
                     : "DSPi Console can't update itself from where it is running. Move it to the Applications folder with Finder to install updates from here; until then, updates open the release page.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Global Settings Tab
//
// Houses every setting that lives in the device's flash directory
// (board-level configuration that doesn't travel with presets).
// Unlike the rest of the Settings tabs, edits here are staged in a
// local draft and not pushed to the firmware until the user clicks
// Save — that way the firmware's directory sector isn't written on
// every individual picker change.
//
// Settings included:
//   • Startup Preset (mode + default slot)
//   • Master Volume persistence mode
//   • Output Configuration persistence mode (independent / with-preset)
//   • DAC Hardware Mute config (enable / polarity / pin / hold / release)
struct GlobalSettingsDraft: Equatable {
    var presetStartupMode: Int
    var presetDefaultSlot: Int
    var presetMasterVolumeMode: Int
    var presetOutputConfigMode: Int
    var dacHwMuteConfig: DacHwMuteConfig
    /// Requested option ID; 0 on firmware without the setting.
    var outputLatencyId: UInt8

    static func from(_ vm: DSPViewModel) -> GlobalSettingsDraft {
        GlobalSettingsDraft(
            presetStartupMode:      vm.presetStartupMode,
            presetDefaultSlot:      vm.presetDefaultSlot,
            presetMasterVolumeMode: vm.presetMasterVolumeMode,
            presetOutputConfigMode: vm.presetOutputConfigMode,
            dacHwMuteConfig:        vm.dacHwMuteConfig,
            outputLatencyId:        vm.outputLatencySupported ? vm.outputLatencyStatus.requestedId : 0
        )
    }
}

/// Snapshot of the device-global output configuration (pins, output types, I2S
/// clocks, S/PDIF RX). These edits apply live to RAM; this captures a baseline
/// so we can detect/revert changes that haven't been flashed yet.
struct OutputConfigSnapshot: Equatable {
    var limiterOutputs: [LimiterOutputSettings]
    var decodeConfig: DecodeConfig
    var outputPins: [UInt8]
    var outputPinsR: [UInt8]
    var pwmLevels: [UInt8]
    var outputSlotTypes: [UInt8]
    var i2sBckPin: UInt8
    var mckEnabled: Bool
    var mckPin: UInt8
    var mckMultiplier: Int
    var spdifRxPin: UInt8
    var spdifRxPinsExt: [UInt8]
    var spdifRxEnabled: Bool
    var spdifRxCount: Int
    var i2sInputEnabled: Bool
    var i2sRxPins: [UInt8]
    var i2sInputChannels: Int
    var i2sInputRateHz: UInt32
    var i2sClockMode: UInt8
    var i2sClockPinMode: UInt8
    var i2sBckPinSlave: UInt8
    var adatEnabled: Bool
    var adatPin: UInt8
}

/// App-lifetime owner of pending (unsaved) Settings changes, so the save bar
/// survives navigation between pages and the Settings window being closed and
/// reopened. Independent categories of pending change:
///
///  - Global parameters: staged in `globalDraft` and not applied until saved
///    (the firmware setters apply + persist on Save).
///  - Output config (independent mode only): pin/type/clock/RX, output
///    limiter and AC-3 / DTS decode edits apply LIVE to RAM as they're made; "dirty" means they
///    haven't been flashed yet.
///    Save calls `saveOutputConfig()`; Revert re-applies the captured baseline.
///  - Input source and board names: typed into `sourceNameEdits` and
///    `deviceNameEdit`, written on Save.
///
/// One Save / one Revert acts on whatever is pending. Dirtiness is gated on
/// actual user edits, so fresh device data (on connect) never looks unsaved.
final class SettingsSaveCoordinator: ObservableObject {
    static let shared = SettingsSaveCoordinator()
    private var vm: DSPViewModel { AppState.shared.viewModel }

    // Category B - Global Parameters
    @Published var globalDraft: GlobalSettingsDraft
    /// True once the user has edited the global draft since the last clean point.
    @Published var globalUserEdited = false

    // Category A - Output config (live edits, flash on save)
    @Published var outputConfigDirty = false
    private var outputBaseline: OutputConfigSnapshot

    // Category C - Control Surfaces (live preview, flash on save; spec §3.5).
    // The device owns the dirty flag, so there is no draft to hold here.
    /// True while any deferred Control Surfaces operation is in flight (apply,
    /// IR learn, save, revert). They share one device status channel (spec
    /// §3.2), so every UI that can start one serializes on this.
    @Published private(set) var csBusy = false
    /// Backing count for `csBusy`. A count, not a bool: the page and this
    /// coordinator both start operations, and the page's view can be torn down
    /// mid-flight - a bool would let that re-enable Save during a flash write.
    private var csOpsInFlight = 0
    /// Bumped after a Control Surfaces revert lands, so the page can re-seed its
    /// drafts from the restored config.
    @Published private(set) var csReloadToken = 0

    // Category D - Input source and board names: typed edits stay here until
    // Save, which sends every changed name back to back so the device can
    // usually write them in one flash pass.
    /// Edited text by source ID. A source with no entry shows its stored name.
    @Published var sourceNameEdits: [Int: String] = [:]
    /// Edited board name; nil shows the stored one.
    @Published var deviceNameEdit: String?

    /// Serial of the device the pending state belongs to. When the selection
    /// moves to a *different* device, pending edits are discarded - the draft
    /// and baseline were captured from the old device and must never be
    /// saved/reverted onto the new one. A re-plug of the same unit keeps them.
    private var lastDeviceSerial: String?
    private var cancellables = Set<AnyCancellable>()

    private init() {
        let vm = AppState.shared.viewModel
        globalDraft = GlobalSettingsDraft.from(vm)
        outputBaseline = SettingsSaveCoordinator.snapshot(vm)
        lastDeviceSerial = vm.selectedDevice?.serial

        // Watch device identity. This also covers switches that bypass
        // DSPViewModel.switchToDevice (e.g. the auto-switch to a surviving
        // device when the selected one is unplugged).
        vm.$selectedDevice
            .receive(on: RunLoop.main)
            .sink { [weak self] device in
                self?.noteSelectedDevice(device)
            }
            .store(in: &cancellables)
    }

    private func noteSelectedDevice(_ device: DSPiDevice?) {
        // nil means all devices are gone; keep the last identity so a re-plug
        // of the same unit preserves any pending edits.
        guard let serial = device?.serial else { return }
        guard let last = lastDeviceSerial else {
            lastDeviceSerial = serial
            return
        }
        if serial != last {
            lastDeviceSerial = serial
            resetForNewDevice()
        }
    }

    /// Discard all pending state when the selection moves to another device.
    /// The re-seeded draft may briefly hold the old device's values (the new
    /// device's fetch is still in flight); fetchAll's completion refresh
    /// replaces them, and nothing is dirty in the meantime.
    // `csBusy` is deliberately not reset here: in-flight operations release
    // their own claim, and zeroing the count would let a late release clear a
    // claim taken for the new device.
    private func resetForNewDevice() {
        globalUserEdited = false
        outputConfigDirty = false
        sourceNameEdits = [:]
        deviceNameEdit = nil
        globalDraft = GlobalSettingsDraft.from(vm)
        outputBaseline = SettingsSaveCoordinator.snapshot(vm)
    }

    private static func snapshot(_ vm: DSPViewModel) -> OutputConfigSnapshot {
        OutputConfigSnapshot(
            limiterOutputs: vm.limiter.outputs,
            decodeConfig: vm.decodeConfig,
            outputPins: vm.outputPins,
            outputPinsR: vm.outputPinsR,
            pwmLevels: vm.pwmLevels,
            outputSlotTypes: vm.outputSlotTypes,
            i2sBckPin: vm.i2sBckPin,
            mckEnabled: vm.mckEnabled,
            mckPin: vm.mckPin,
            mckMultiplier: vm.mckMultiplier,
            spdifRxPin: vm.spdifRxPin,
            spdifRxPinsExt: vm.spdifRxPinsExt,
            spdifRxEnabled: vm.spdifRxEnabled,
            spdifRxCount: vm.spdifRxCount,
            i2sInputEnabled: vm.i2sInputEnabled,
            i2sRxPins: vm.i2sRxPins,
            i2sInputChannels: vm.i2sInputChannels,
            i2sInputRateHz: vm.i2sInputRateHz,
            i2sClockMode: vm.i2sClockMode,
            i2sClockPinMode: vm.i2sClockPinMode,
            i2sBckPinSlave: vm.i2sBckPinSlave,
            adatEnabled: vm.adatEnabled,
            adatPin: vm.adatPin
        )
    }

    // MARK: Dirty state

    var globalDirty: Bool { globalUserEdited && globalDraft != GlobalSettingsDraft.from(vm) }
    var outputDirty: Bool {
        outputConfigDirty && vm.presetOutputConfigMode == OUTPUT_CONFIG_MODE_INDEPENDENT
    }
    /// Control Surfaces applies are live-only previews until CS.SAVE; the
    /// device reports the unsaved state, so this is just a passthrough.
    var csDirty: Bool { vm.controlSurfacesSupported && vm.csDirty }
    /// Edited source names that differ from the stored ones, trimmed as saved.
    var pendingSourceNames: [Int: String] {
        var out: [Int: String] = [:]
        for (src, text) in sourceNameEdits where vm.inputSourceNames.indices.contains(src) {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed != vm.inputSourceNames[src] { out[src] = trimmed }
        }
        return out
    }
    var sourceNamesDirty: Bool { vm.inputSourceNamesSupported && !pendingSourceNames.isEmpty }
    /// The edited board name when it differs from the stored one, trimmed as saved.
    var pendingDeviceName: String? {
        guard let text = deviceNameEdit else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed == vm.deviceName ? nil : trimmed
    }
    var deviceNameDirty: Bool { vm.deviceNameSupported && pendingDeviceName != nil }
    var hasPendingChanges: Bool {
        globalDirty || outputDirty || csDirty || sourceNamesDirty || deviceNameDirty
    }

    // MARK: Control Surfaces operation gate

    /// Claim the shared Control Surfaces status channel for one deferred
    /// operation. Main thread only. Every path that ends the operation -
    /// including the ones that abandon it (failed arm, cancel, device switch) -
    /// must release exactly once, or the bar's Save stays disabled for good.
    func beginCsOperation() {
        csOpsInFlight += 1
        csBusy = true
    }

    /// Release one claim taken by `beginCsOperation()`. Main thread only.
    func endCsOperation() {
        csOpsInFlight = max(0, csOpsInFlight - 1)
        csBusy = csOpsInFlight > 0
    }

    // MARK: Global draft editing

    /// Binding for a global-draft field that marks the draft user-edited on write.
    func draftBinding<T>(_ keyPath: WritableKeyPath<GlobalSettingsDraft, T>) -> Binding<T> {
        Binding(
            get: { self.globalDraft[keyPath: keyPath] },
            set: { self.globalDraft[keyPath: keyPath] = $0; self.globalUserEdited = true }
        )
    }

    /// Re-sync the draft to the device's current values (for display) when the
    /// user hasn't edited it - called when the Global page appears / reconnects.
    func refreshGlobalDraftIfClean() {
        if !globalUserEdited { globalDraft = GlobalSettingsDraft.from(vm) }
    }

    // MARK: Source-name editing

    /// Binding for one source's name field. Typing only edits the draft; an
    /// entry that matches the stored name again is dropped.
    func sourceNameBinding(_ source: Int) -> Binding<String> {
        Binding(
            get: { self.sourceNameEdits[source] ?? self.storedSourceName(source) },
            set: { new in
                let clean = DSPViewModel.sanitizeInputSourceName(new)
                self.sourceNameEdits[source] = clean == self.storedSourceName(source) ? nil : clean
            }
        )
    }

    private func storedSourceName(_ source: Int) -> String {
        vm.inputSourceNames.indices.contains(source) ? vm.inputSourceNames[source] : ""
    }

    /// Binding for the board name field, with the same draft rules.
    var deviceNameBinding: Binding<String> {
        Binding(
            get: { self.deviceNameEdit ?? self.vm.deviceName },
            set: { new in
                let clean = DSPViewModel.sanitizeInputSourceName(new)
                self.deviceNameEdit = clean == self.vm.deviceName ? nil : clean
            }
        )
    }

    // MARK: Output-config editing

    /// Call at the start of any output-config edit. On the first edit since the
    /// last clean point (independent mode only), captures the pre-edit committed
    /// config as the revert baseline.
    func beginOutputEdit() {
        guard vm.presetOutputConfigMode == OUTPUT_CONFIG_MODE_INDEPENDENT else { return }
        if !outputConfigDirty {
            outputBaseline = SettingsSaveCoordinator.snapshot(vm)
            outputConfigDirty = true
        }
    }

    // MARK: Save / Revert

    func save() {
        let doGlobal = globalDirty
        let doOutput = outputDirty
        let doCs = csDirty
        let names = sourceNamesDirty ? pendingSourceNames : [:]
        let sentEdits = sourceNameEdits
        let boardName = deviceNameDirty ? pendingDeviceName : nil
        let sentBoardEdit = deviceNameEdit
        guard doGlobal || doOutput || doCs || !names.isEmpty || boardName != nil else { return }
        if doCs { beginCsOperation() }
        let pending = globalDraft
        let deviceState = GlobalSettingsDraft.from(vm)
        let vm = self.vm
        // Scope the save to the device it was issued for; if a switch lands
        // mid-sequence, stop rather than write the remainder to the new
        // device (noteSelectedDevice has already reset the pending state).
        let generation = vm.transport.generation
        DispatchQueue.global(qos: .userInitiated).async {
            // Every exit releases the claim, or the shared bar's buttons stay
            // disabled after a save abandoned by a device switch.
            defer { if doCs { DispatchQueue.main.async { self.endCsOperation() } } }
            guard vm.transport.generation == generation else { return }
            if doGlobal {
                if pending.presetStartupMode != deviceState.presetStartupMode
                    || pending.presetDefaultSlot != deviceState.presetDefaultSlot {
                    vm.setPresetStartup(mode: pending.presetStartupMode, defaultSlot: pending.presetDefaultSlot)
                }
                if pending.presetMasterVolumeMode != deviceState.presetMasterVolumeMode {
                    vm.setMasterVolumeMode(pending.presetMasterVolumeMode)
                }
                if pending.presetOutputConfigMode != deviceState.presetOutputConfigMode {
                    vm.setOutputConfigMode(pending.presetOutputConfigMode)
                }
                if pending.dacHwMuteConfig != deviceState.dacHwMuteConfig {
                    vm.setDacHwMuteConfig(pending.dacHwMuteConfig)
                }
                if pending.outputLatencyId != deviceState.outputLatencyId, pending.outputLatencyId != 0 {
                    vm.setOutputLatency(pending.outputLatencyId)
                }
            }
            if doOutput {
                guard vm.transport.generation == generation else { return }
                _ = vm.saveOutputConfig()
            }
            // Control Surfaces persists its whole live config in one directory
            // write (spec §3.5); `csDirty` clears from the device's own flag, so
            // a failed save simply leaves the bar up for a retry.
            if doCs, vm.transport.generation == generation {
                _ = vm.csSave()
            }
            for (src, name) in names.sorted(by: { $0.key < $1.key }) {
                guard vm.transport.generation == generation else { return }
                vm.setInputSourceName(source: src, name: name)
            }
            if let boardName, vm.transport.generation == generation {
                vm.setDeviceName(boardName)
            }
            DispatchQueue.main.async {
                guard vm.transport.generation == generation else { return }
                // Keep any field edited again while the save was in flight.
                for (src, text) in sentEdits where self.sourceNameEdits[src] == text {
                    self.sourceNameEdits[src] = nil
                }
                if boardName != nil, self.deviceNameEdit == sentBoardEdit {
                    self.deviceNameEdit = nil
                }
                self.globalUserEdited = false
                self.outputConfigDirty = false
                self.globalDraft = GlobalSettingsDraft.from(vm)
            }
        }
    }

    func revert() {
        sourceNameEdits = [:]
        deviceNameEdit = nil
        if globalDirty {
            globalUserEdited = false
            globalDraft = GlobalSettingsDraft.from(vm)
        }
        if csDirty { revertControlSurfaces() }
        if outputDirty {
            let base = outputBaseline
            let vm = self.vm
            // Scope the restore to the device the baseline was captured from:
            // if a switch lands mid-sequence, the remaining pin/clock writes
            // must not reconfigure the newly selected device.
            let generation = vm.transport.generation
            DispatchQueue.global(qos: .userInitiated).async {
                func stillCurrent() -> Bool { vm.transport.generation == generation }
                guard stillCurrent() else { return }
                // Restore the live config to the baseline through the shared
                // routine: releases, stores, moves and starts in the order the
                // pin rules need, and swaps pins through a free one if needed.
                let current = DispatchQueue.main.sync { vm.currentPinIOConfig() }
                var target = current
                if current.slotTypes != nil { target.slotTypes = Array(base.outputSlotTypes.prefix(vm.numOutputSlots)) }
                if current.outputPins != nil { target.outputPins = Array(base.outputPins.prefix(vm.numOutputSlots)) }
                if current.outputPinsR != nil { target.outputPinsR = Array(base.outputPinsR.prefix(vm.numOutputSlots)) }
                if current.pwmLevels != nil { target.pwmLevels = Array(base.pwmLevels.prefix(vm.numOutputSlots)) }
                target.inputSource = nil
                if current.bckPins != nil {
                    target.bckPins = [base.i2sBckPin, base.i2sBckPinSlave]
                    target.mckEnabled = base.mckEnabled
                    target.mckPin = base.mckPin
                    target.mckMultiplier = base.mckMultiplier
                }
                if current.clockPinMode != nil { target.clockPinMode = base.i2sClockPinMode }
                if current.clockMode != nil { target.clockMode = base.i2sClockMode }
                if let pins = current.spdifPins {
                    target.spdifPins = pins.indices.map { i in
                        i == 0 ? base.spdifRxPin : (i - 1 < base.spdifRxPinsExt.count ? base.spdifRxPinsExt[i - 1] : pins[i])
                    }
                    target.spdifEnabled = base.spdifRxEnabled
                    target.spdifCount = min(base.spdifRxCount, pins.count)
                }
                if let pins = current.i2sRxPins {
                    target.i2sEnabled = base.i2sInputEnabled
                    target.i2sChannels = base.i2sInputChannels
                    target.i2sRxPins = pins.indices.map { $0 < base.i2sRxPins.count ? base.i2sRxPins[$0] : pins[$0] }
                    target.i2sRate = base.i2sInputRateHz
                }
                if current.adatPin != nil {
                    target.adatPin = base.adatPin
                    target.adatEnabled = base.adatEnabled
                }
                // Not part of the baseline: leave as they are.
                target.adatInPin = nil
                target.adatInClockMode = nil
                target.adatInEnabled = nil
                let routine = vm.applyPinIO(current: current, target: target)
                guard stillCurrent() else { return }
                if !routine.problems.isEmpty {
                    DeviceRefusal.notice.show("Revert could not restore everything",
                                              detail: (routine.problems + routine.notes).joined(separator: "\n"))
                } else if !routine.notes.isEmpty {
                    DeviceRefusal.notice.show(routine.notes[0], detail: routine.notes.joined(separator: "\n"))
                }
                DispatchQueue.main.async {
                    guard stillCurrent() else { return }
                    // Output limiters last, on main: their setters publish.
                    if vm.firmwareSupportsLimiter {
                        var targets: [Int: LimiterOutputSettings] = [:]
                        for k in 0..<min(vm.numOutputChannels, base.limiterOutputs.count)
                        where vm.limiter.outputs[k] != base.limiterOutputs[k] {
                            targets[k] = base.limiterOutputs[k]
                        }
                        if !targets.isEmpty { vm.applyLimiterSettings(targets) }
                    }
                    vm.setDecodeConfig(base.decodeConfig)
                    self.outputConfigDirty = false
                }
            }
        }
    }

    /// Discard the Control Surfaces live preview (CS.REVERT; spec §3.5).
    /// The device restores the stored bindings, names, and IR commands and
    /// clears `dirty`; `csReloadToken` then tells the page to re-seed its
    /// drafts from what came back.
    private func revertControlSurfaces() {
        beginCsOperation()
        let vm = self.vm
        let generation = vm.transport.generation
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                DispatchQueue.main.async {
                    self.endCsOperation()
                    self.csReloadToken &+= 1
                }
            }
            guard vm.transport.generation == generation else { return }
            _ = vm.csRevert()
        }
    }
}

/// Shared save/revert bar shown at the bottom of any Settings page while there
/// are pending changes (global draft, live output-config edits, and/or the
/// Control Surfaces live preview, none yet flashed). One Save / one Revert acts
/// on whatever is pending, so pages never stack bars of their own.
private struct SettingsSaveBar: View {
    @ObservedObject var coordinator = SettingsSaveCoordinator.shared
    @ObservedObject var vm = AppState.shared.viewModel

    /// True when the only pending change is the Control Surfaces live preview.
    private var csOnly: Bool {
        coordinator.csDirty && !coordinator.globalDirty && !coordinator.outputDirty
            && !coordinator.sourceNamesDirty && !coordinator.deviceNameDirty
    }

    /// Control Surfaces changes are already live, so say so when that is all
    /// that's pending; anything else is a plain not-yet-written-to-flash edit.
    private var subtitle: String {
        csOnly ? "Your controls are live now; saving keeps them across a reboot."
               : "Saving writes these settings to the device's flash."
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundColor(.orange)
                    .font(.caption)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Unsaved changes")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 8)
            if coordinator.csBusy { ProgressView().controlSize(.small) }
            // Revert stays available offline because the global draft is
            // app-side; a Control Surfaces revert is a device operation, so
            // offline it would silently do nothing when it's all that's pending.
            Button("Revert") { coordinator.revert() }
                .disabled(coordinator.csBusy || (csOnly && !vm.isDeviceConnected))
            Button("Save") { coordinator.save() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(coordinator.csBusy || !vm.isDeviceConnected)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
        }
    }
}

struct GlobalSettingsTab: View {
    @ObservedObject private var vm = AppState.shared.viewModel
    @ObservedObject private var linkStatus = AppState.shared.linkStatus
    @ObservedObject private var navigator = SettingsNavigator.shared
    @ObservedObject private var coordinator = SettingsSaveCoordinator.shared

    /// Read access to the shared global-params draft. Edits go through
    /// `coordinator.draftBinding(...)` so they're tracked centrally.
    private var draft: GlobalSettingsDraft { coordinator.globalDraft }

    private var muteWiredOnly: Bool { !linkStatus.isAvailable(VC.OUTPUT.DAC_MUTE_CONFIG, set: true) }

    private func slotLabel(_ slot: Int) -> String {
        let display = slot + 1
        let name: String
        if vm.isPresetOccupied(slot) {
            let trimmed = vm.presetNames[slot].trimmingCharacters(in: .whitespacesAndNewlines)
            name = trimmed.isEmpty ? "Preset \(slot + 1)" : trimmed
        } else {
            name = "Empty"
        }
        return "\(display): \(name)"
    }

    var body: some View {
        ScrollViewReader { proxy in
        Form {
            // MARK: Device Name
            if vm.deviceNameSupported {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "tag")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Name")
                            Text(vm.selectedDevice.map { "Serial \($0.serial)" } ?? "")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 12)
                        DraftNameField(name: coordinator.deviceNameBinding,
                                       edited: coordinator.pendingDeviceName != nil,
                                       clearHelp: "Remove the name")
                    }
                    .padding(.vertical, 2)
                } header: {
                    Label("Device Name", systemImage: "cpu")
                } footer: {
                    Text("Stored on the device, so it keeps this name on any computer or DSPi Link hub. Shown in the device picker and on the front panel.")
                        .font(.caption2).foregroundColor(.secondary)
                }
            }

            // MARK: Startup Preset
            Section {
                Picker("Mode", selection: coordinator.draftBinding(\.presetStartupMode)) {
                    Text("Specified Default").tag(0)
                    Text("Last Used").tag(1)
                }

                if draft.presetStartupMode == 0 {
                    Picker("Default Preset", selection: coordinator.draftBinding(\.presetDefaultSlot)) {
                        ForEach(0..<10, id: \.self) { slot in
                            Text(slotLabel(slot)).tag(slot)
                        }
                    }
                }

                Text("Choose which preset loads when the device powers on.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } header: {
                Label("Startup Preset", systemImage: "power")
            }

            // MARK: External Mute Control (DAC Hardware Mute — firmware-gated)
            if vm.dacHwMuteSupported {
                Section {
                    if muteWiredOnly { WiredOnlyCaption() }
                    // Changing the pin or polarity retargets/reasserts the mute
                    // line while the DAC is running, which can drive a loud
                    // transient straight into the amplifier.
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.orange)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Adjust only with audio stopped")
                                .font(.callout.weight(.semibold))
                            Text("Changing these settings while audio is playing can send a loud pop or full-level transient to your amplifier and speakers. Stop playback before making changes.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Toggle(isOn: Binding(
                        get: { draft.dacHwMuteConfig.enabled },
                        set: { newVal in
                            coordinator.globalDraft.dacHwMuteConfig.enabled = newVal
                            // A board that never stored a mute config reads back
                            // a hold of 0, which the device refuses on enable
                            // (1-500 ms): start from the firmware default.
                            if newVal && coordinator.globalDraft.dacHwMuteConfig.holdMs < DAC_HW_MUTE_HOLD_MIN_MS {
                                coordinator.globalDraft.dacHwMuteConfig.holdMs = 5
                            }
                            // Enabling with no pin is nonsensical - auto-assign
                            // the first available GPIO so the user doesn't see an
                            // empty picker the moment they flip the switch on.
                            if newVal && coordinator.globalDraft.dacHwMuteConfig.pin == DAC_HW_MUTE_PIN_NONE {
                                if let firstFree = vm.pinMap.snapshot.avail[.dacMute]?.freePins().first {
                                    coordinator.globalDraft.dacHwMuteConfig.pin = firstFree
                                }
                            }
                            coordinator.globalUserEdited = true
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Enable Automatic Mute")
                                .font(.body)
                            Text("Briefly mute an external DAC or amplifier to suppress loud pops during system state changes.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .watchesPinMap(vm)
                    .disabled(muteWiredOnly)

                    if draft.dacHwMuteConfig.enabled {
                        HStack {
                            Image(systemName: "bolt.horizontal")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            Text("Polarity")
                            Spacer()
                            Picker("", selection: coordinator.draftBinding(\.dacHwMuteConfig.activeLow)) {
                                Text("Active Low").tag(true)
                                Text("Active High").tag(false)
                            }
                            .labelsHidden()
                            .fixedSize()
                            .disabled(muteWiredOnly)
                        }

                        HStack {
                            Image(systemName: "speaker.slash")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            Text("Mute Pin")
                            Spacer()
                            // No "None" entry - the enable toggle is the
                            // master switch.  The picker only shows while the
                            // draft is enabled, and the apply claims the pin,
                            // so held pins are shown but cannot be picked.
                            PinPopUpButton(
                                choices: vm.pinChoices(vm.pinMap.snapshot.avail[.dacMute], mode: .claim,
                                                       function: .dacMute,
                                                       current: draft.dacHwMuteConfig.pin == DAC_HW_MUTE_PIN_NONE
                                                           ? nil : draft.dacHwMuteConfig.pin),
                                selection: draft.dacHwMuteConfig.pin == DAC_HW_MUTE_PIN_NONE ? nil : draft.dacHwMuteConfig.pin,
                                enabled: vm.pinEditUnavailableReason(.dacMute) == nil
                            ) { pin in
                                coordinator.globalDraft.dacHwMuteConfig.pin = pin
                                coordinator.globalUserEdited = true
                            }
                            .help(vm.pinEditUnavailableReason(.dacMute) ?? "")
                            .frame(width: 92)
                        }

                        // Hold / release timing, staged in the draft.
                        globalMsPicker(label: "Hold Time",
                                       tooltip: "Mute-attack wait before clock-stop",
                                       options: [5, 10, 20, 50, 100],
                                       binding: coordinator.draftBinding(\.dacHwMuteConfig.holdMs))
                            .disabled(muteWiredOnly)

                        globalMsPicker(label: "Release Time",
                                       tooltip: "Wait after un-mute before audio resumes",
                                       options: [0, 5, 10, 20, 50, 100],
                                       binding: coordinator.draftBinding(\.dacHwMuteConfig.releaseMs))
                            .disabled(muteWiredOnly)

                        HStack {
                            Image(systemName: "play.circle")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Test")
                                Text("Toggle automatic mute for one second to confirm hardware configuration.")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("Start") {
                                DispatchQueue.global(qos: .userInitiated).async {
                                    _ = vm.testDacHwMute()
                                }
                            }
                            .disabled(vm.dacHwMuteConfig.pin == DAC_HW_MUTE_PIN_NONE
                                      || !vm.dacHwMuteConfig.enabled
                                      || coordinator.globalDirty)
                            .help(coordinator.globalDirty
                                  ? "Save your changes first to test the mute pin."
                                  : "Begins one-second test.")
                        }
                    }
                } header: {
                    Label("External Mute Control", systemImage: "speaker.slash")
                }
            }

            // MARK: Output Latency (firmware-gated)
            if vm.outputLatencySupported && !vm.outputLatencyOptions.isEmpty {
                Section {
                    Picker("Target", selection: latencyDraftBinding) {
                        ForEach(vm.outputLatencyOptions) { option in
                            Text(latencyOptionLabel(option)).tag(option.id)
                        }
                        if !vm.outputLatencyOptions.contains(where: { $0.id == draft.outputLatencyId }) {
                            Text("-").tag(draft.outputLatencyId)
                        }
                    }

                    Text(latencyCaption)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Label("Latency", systemImage: "timer")
                }
            }

            // MARK: Master Volume Persistence
            Section {
                Picker("Mode", selection: coordinator.draftBinding(\.presetMasterVolumeMode)) {
                    Text("Independent").tag(MASTER_VOLUME_MODE_INDEPENDENT)
                    Text("With Preset").tag(MASTER_VOLUME_MODE_WITH_PRESET)
                }

                if draft.presetMasterVolumeMode == MASTER_VOLUME_MODE_INDEPENDENT {
                    Text("Master volume is stored on the device independently of presets and applied at boot. Loading a preset never changes it.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("Master volume is part of each preset. Saved with the preset, restored on preset load.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } header: {
                Label("Master Volume", systemImage: "speaker.wave.2")
            }

            // MARK: Output Configuration Persistence
            Section {
                Picker("Mode", selection: coordinator.draftBinding(\.presetOutputConfigMode)) {
                    Text("Independent").tag(OUTPUT_CONFIG_MODE_INDEPENDENT)
                    Text("With Preset").tag(OUTPUT_CONFIG_MODE_WITH_PRESET)
                }

                if draft.presetOutputConfigMode == OUTPUT_CONFIG_MODE_INDEPENDENT {
                    Text("Input and output configuration is stored on the device independently and applied at boot. Loading a preset never changes your wiring.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("Input and output configuration is part of each preset. Saved with the preset and restored on preset load.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } header: {
                Label("Hardware Configuration", systemImage: "cable.connector")
            }
            .id("outputConfig")

        }
        .formStyle(.grouped)
        .onAppear {
            coordinator.refreshGlobalDraftIfClean()
            scrollToOutputConfigIfNeeded(proxy)
            refreshOutputLatency()
        }
        .onChange(of: vm.isDeviceConnected) { connected in
            // On (re)connect, refresh the draft from the device's freshly
            // fetched values - but only when the user hasn't staged edits.
            if connected { coordinator.refreshGlobalDraftIfClean() }
        }
        // Which latency options run as themselves depends on the input source.
        .onChange(of: vm.inputSource) { _ in refreshOutputLatency() }
        // So does a decoding bitstream, which floors the options at 4 ms.
        .onChange(of: vm.bitstreamStatus.isDecoding) { _ in refreshOutputLatency() }
        // And a PWM slot, which bars the options below 3 ms.
        .onChange(of: vm.anySlotIsPWM) { _ in refreshOutputLatency() }
        .onChange(of: navigator.scrollTarget) { _ in
            scrollToOutputConfigIfNeeded(proxy)
        }
        }
        // The save bar is shared across all Settings pages (see SettingsView).
    }

    /// Deep-link handler: when another page sets the scroll target to
    /// "outputConfig", scroll the Output Configuration section into view.
    private func scrollToOutputConfigIfNeeded(_ proxy: ScrollViewProxy) {
        guard navigator.scrollTarget == "outputConfig" else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            withAnimation { proxy.scrollTo("outputConfig", anchor: .top) }
            navigator.scrollTarget = nil
        }
    }

    /// Re-read the latency table off main, then re-seed an unedited draft from it.
    private func refreshOutputLatency() {
        guard vm.isDeviceConnected else { return }
        let vm = self.vm
        DispatchQueue.global(qos: .userInitiated).async {
            vm.fetchOutputLatency()
            DispatchQueue.main.async { SettingsSaveCoordinator.shared.refreshGlobalDraftIfClean() }
        }
    }

    /// The menu Picker cannot disable single items on macOS, so a pick the device
    /// would refuse (a NOT_PWM option while a slot runs PWM) is dropped here.
    private var latencyDraftBinding: Binding<UInt8> {
        let base = coordinator.draftBinding(\.outputLatencyId)
        return Binding(
            get: { base.wrappedValue },
            set: { id in
                if vm.anySlotIsPWM, vm.outputLatencyOptions.first(where: { $0.id == id })?.notPWM == true { return }
                base.wrappedValue = id
            }
        )
    }

    private func latencyOptionLabel(_ option: OutputLatencyOption) -> String {
        let ms = formatLatencyMs(option.latencyUs)
        if option.notPWM && vm.anySlotIsPWM { return "\(ms) (unavailable with PWM)" }
        if option.id == OUTPUT_LATENCY_DEFAULT_ID { return "\(ms) (default)" }
        return ms
    }

    /// Explains the trade-off and, when the rate caps the selected option, what
    /// it actually runs as (the device reports this per option).  The USB
    /// fallback for stream-only options is covered by the closing sentence.
    private var latencyCaption: String {
        var text = "Lower values reduce the delay from input to output. Higher values may benefit sources exhibiting high jitter in the event of audio stutters."
        if let option = vm.outputLatencyOptions.first(where: { $0.id == draft.outputLatencyId }),
           option.available, option.effectiveUs != option.latencyUs {
            text += " At the current sample rate the output buffer is smaller than this, so it runs as \(formatLatencyMs(option.effectiveUs))."
        }
        text += " Values less than 2ms have no effect upon USB Audio."
        if vm.anySlotIsPWM {
            text += " Values below 3 ms are unavailable while any output slot is set to PWM."
            // A stored request from before the switch (a preset or boot) runs as the first allowed option.
            if let option = vm.outputLatencyOptions.first(where: { $0.id == draft.outputLatencyId }), option.notPWM {
                text += " The selected value is kept but runs as \(formatLatencyMs(vm.outputLatencyStatus.effectiveUs)) until no slot is PWM."
            }
        }
        if vm.bitstreamStatus.isDecoding {
            text += " While an AC-3 or DTS stream decodes, values below 4 ms run as 4 ms."
        }
        return text
    }

    @ViewBuilder
    private func globalMsPicker(label: String,
                                tooltip: String,
                                options: [UInt16],
                                binding: Binding<UInt16>) -> some View {
        HStack {
            Image(systemName: "timer")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 16)
            Text(label).help(tooltip)
            Spacer()
            Picker("", selection: binding) {
                ForEach(options, id: \.self) { ms in
                    Text("\(ms) ms").tag(ms)
                }
                if !options.contains(binding.wrappedValue) {
                    Text("\(binding.wrappedValue) ms").tag(binding.wrappedValue)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

}

/// Preferences for the device's spectrum analyser.
///
/// Two kinds of setting sit together here, and the difference matters. Where
/// the strips appear and how they are drawn are the Console's own preferences.
/// The transform size, the averaging and the peak-hold decay belong to the
/// device, but the analyser is transient - the firmware forgets them at every
/// power cycle - so the Console is the only place they can be remembered, and
/// it pushes them whenever a view starts watching.
struct SpectrumSettingsTab: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var vm = AppState.shared.viewModel
    @ObservedObject private var engine = AppState.shared.viewModel.rta

    private func push() { engine.setOptions(settings.rtaOptions) }

    /// Sizes this device offers, from the caps where they have been read and
    /// from the protocol's own range before that, so the picker never offers a
    /// size the device would STALL.
    private var availableOrders: [Int] {
        let lo = Int(engine.caps.fftOrderMin), hi = Int(engine.caps.fftOrderMax)
        guard engine.supported, hi >= lo else { return Array(RTA_ORDER_MIN...RTA_ORDER_MAX) }
        return Array(lo...hi)
    }

    /// The offered size nearest the stored preference, so a preference left
    /// behind by a device or a build with a larger ceiling still selects
    /// something in the picker instead of showing a blank.
    private var selectedOrder: Int {
        guard let lo = availableOrders.first, let hi = availableOrders.last else { return settings.rtaFftOrder }
        return min(max(settings.rtaFftOrder, lo), hi)
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Spectrum Strength: \(Int(settings.rtaGraphOpacity * 100))%")
                        .font(.body)
                    Slider(value: $settings.rtaGraphOpacity, in: 0.3...1.0, step: 0.05)
                    Text("How far the fill comes forward behind the curves when the spectrum is drawn on the response graph.")
                        .font(.caption).foregroundColor(.secondary)
                }
                .padding(.vertical, 4)

                Toggle(isOn: $settings.rtaShowPeakHold) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Peak Hold").font(.body)
                        Text("A cap above each band marking its recent maximum")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .padding(.vertical, 4)

                Toggle(isOn: $settings.rtaSmoothingOn) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Smoothing").font(.body)
                        Text("Glides the spectrum between device frames the way the peak meters glide between polls. It matters most with several channels selected, where one channel refreshes only every few hundred milliseconds and the picture would otherwise step.")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .padding(.vertical, 4)
            } header: {
                Label("Display", systemImage: "rectangle.3.group")
            } footer: {
                Text("Choose which channels to show, and whether to draw them on the response graph, as bars, or both, from the gear button at the top right of the response graph. The analyser only runs while something is watching it, so with the spectrum hidden and the analyser window closed the device stops it and spends nothing.")
                    .font(.caption).foregroundColor(.secondary)
            }

            Section {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Floor").font(.body)
                            Picker("", selection: $settings.rtaFloorDB) {
                                Text("-60 dB").tag(-60.0)
                                Text("-90 dB").tag(-90.0)
                                Text("-120 dB").tag(-120.0)
                            }
                            .labelsHidden()
                        }
                        Spacer()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Ceiling").font(.body)
                            Picker("", selection: $settings.rtaCeilingDB) {
                                Text("0 dBFS").tag(0.0)
                                Text("+6 dBFS").tag(6.0)
                                Text("+12 dBFS").tag(12.0)
                            }
                            .labelsHidden()
                        }
                    }
                    Text("Six decibels of headroom above full scale is the default because upmixer channels and hot EQ can legitimately exceed 0 dBFS.")
                        .font(.caption).foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            } header: {
                Label("Vertical Scale", systemImage: "ruler")
            }

            Section {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Transform Size").font(.body)
                        Picker("", selection: Binding(
                            get: { selectedOrder },
                            set: { settings.rtaFftOrder = $0; push() }
                        )) {
                            ForEach(availableOrders, id: \.self) { o in
                                Text("\(1 << o) points").tag(o)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Text("More points resolve lower frequencies, but a frame takes longer to fill, so each channel refreshes less often.")
                            .font(.caption).foregroundColor(.secondary)
                    }


                    Divider()

                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Averaging").font(.body)
                            Picker("", selection: Binding(
                                get: { settings.rtaAvgMs },
                                set: { settings.rtaAvgMs = $0; push() }
                            )) {
                                Text("Off").tag(0)
                                Text("50 ms").tag(50)
                                Text("125 ms").tag(125)
                                Text("300 ms").tag(300)
                                Text("1 s").tag(1000)
                                Text("3 s").tag(3000)
                            }
                            .labelsHidden()
                        }
                        Spacer()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Peak Decay").font(.body)
                            Picker("", selection: Binding(
                                get: { settings.rtaPeakDecayDBs },
                                set: { settings.rtaPeakDecayDBs = $0; push() }
                            )) {
                                Text("Off").tag(0)
                                Text("4 dB/s").tag(4)
                                Text("12 dB/s").tag(12)
                                Text("30 dB/s").tag(30)
                            }
                            .labelsHidden()
                            .disabled(!settings.rtaShowPeakHold)
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Label("Engine", systemImage: "cpu")
            } footer: {
                if vm.isDeviceConnected && !engine.supported {
                    Text("The connected firmware has no spectrum analyser, so these settings have nothing to apply to until it is updated.")
                        .font(.caption).foregroundColor(.orange)
                } else if engine.supported {
                    Text("This device reports \(engine.caps.dynamicRangeDB) dB of usable range and transforms up to \(1 << Int(engine.caps.fftOrderMax)) points.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct GraphingSettingsTab: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.showGraphGlow) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Graph Line Glow")
                            .font(.body)
                        Text("Add a neon glow effect to frequency response curves")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .padding(.vertical, 4)

                Toggle(isOn: $settings.showPhase) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show Phase Response")
                            .font(.body)
                        Text("Overlay the selected channel's phase (degrees) as a dotted line")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .padding(.vertical, 4)

                Toggle(isOn: $settings.phaseUnwrapped) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Unwrap Phase")
                            .font(.body)
                        Text("Show continuous phase instead of wrapping at \u{00B1}180\u{00B0}")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .disabled(!settings.showPhase)
                .padding(.vertical, 4)
            } header: {
                Label("Graph Appearance", systemImage: "sparkles")
            }

            Section {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Line Width: \(settings.graphLineWidth, specifier: "%.1f")pt")
                            .font(.body)
                        Slider(value: $settings.graphLineWidth, in: 1.0...4.0, step: 0.5)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Animation Speed: \(settings.graphAnimationSpeed, specifier: "%.2f")s")
                            .font(.body)
                        Slider(value: $settings.graphAnimationSpeed, in: 0.1...0.5, step: 0.05)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Label("Response Curve", systemImage: "waveform.path")
            }

            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Show Frequency Grid", isOn: $settings.showFrequencyGrid)
                        .toggleStyle(.switch)
                    Toggle("Show Frequency Labels", isOn: $settings.showFrequencyLabels)
                        .toggleStyle(.switch)
                    Toggle("Show dB Grid", isOn: $settings.showDBGrid)
                        .toggleStyle(.switch)
                    Toggle("Show dB Labels", isOn: $settings.showDBLabels)
                        .toggleStyle(.switch)
                    Toggle("Show Frequency Readout", isOn: $settings.showFrequencyReadout)
                        .toggleStyle(.switch)
                    Toggle("Show Gain Readout", isOn: $settings.showLevelReadout)
                        .toggleStyle(.switch)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Grid Opacity: \(Int((settings.graphGridOpacity * 100).rounded()))%")
                            .font(.body)
                        Slider(value: $settings.graphGridOpacity, in: 0...2)
                    }
                    .disabled(!settings.showFrequencyGrid && !settings.showDBGrid)

                    Divider()

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Vertical Range: \(Int(settings.graphDBRange)) dB")
                            .font(.body)
                        Slider(value: Binding(
                            get: { settings.graphDBRange },
                            set: { settings.graphDBRange = $0.rounded() }
                        ), in: 10...100)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        let top = settings.graphDBCenter + settings.graphDBRange / 2
                        let bottom = settings.graphDBCenter - settings.graphDBRange / 2
                        Text("Center: \(Int(settings.graphDBCenter)) dB → \(String(format: "%+.0f", top)) to \(String(format: "%+.0f", bottom))")
                            .font(.body)
                        Slider(value: Binding(
                            get: { settings.graphDBCenter },
                            set: { settings.graphDBCenter = $0.rounded() }
                        ), in: -40...20)
                    }

                    Divider()

                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Min Frequency")
                                .font(.body)
                            Picker("", selection: $settings.graphMinFreq) {
                                Text("10 Hz").tag(10.0)
                                Text("15 Hz").tag(15.0)
                                Text("20 Hz").tag(20.0)
                                Text("50 Hz").tag(50.0)
                                Text("100 Hz").tag(100.0)
                            }
                            .labelsHidden()
                        }
                        Spacer()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Max Frequency")
                                .font(.body)
                            Picker("", selection: $settings.graphMaxFreq) {
                                Text("5 kHz").tag(5000.0)
                                Text("10 kHz").tag(10000.0)
                                Text("20 kHz").tag(20000.0)
                            }
                            .labelsHidden()
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Label("Scale & Grid", systemImage: "ruler")
            }

            Section {
                Toggle("Pop-out graph follows channel selection", isOn: $settings.popoutGraphFollowsSelection)
                    .toggleStyle(.switch)
            } header: {
                Label("Pop-out Window", systemImage: "rectangle.portrait.and.arrow.right")
            }
        }
        .formStyle(.grouped)
    }
}

struct AdvancedSettingsTab: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var vm = AppState.shared.viewModel

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Reset all channel names to factory defaults.")
                        .font(.body)
                    Spacer()
                    Button("Reset") {
                        let defaults = DSPViewModel.defaultChannelNames(for: vm.platformName)
                        DispatchQueue.global(qos: .userInitiated).async {
                            for ch in 0..<vm.numChannels {
                                vm.setChannelName(channel: ch, name: defaults[ch])
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Label("Channel Names", systemImage: "textformat")
            }

            Section {
                Toggle(isOn: $settings.showDebugInfo) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show Debug Information")
                            .font(.body)
                        Text("Display additional diagnostic data in the UI")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .padding(.vertical, 4)
            } header: {
                Label("Diagnostics", systemImage: "ladybug")
            }

            // Behind the debug toggle: every cohort below takes weeks of real
            // use to reach naturally, so without a way to jump to one the
            // branches only ever get exercised by users.
            if settings.showDebugInfo {
                OnboardingDeveloperSection()
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Onboarding Developer Section

/// Puts the app into any onboarding cohort on demand.
///
/// The same overrides are readable as launch arguments, because the two get
/// used at different moments: this panel while working on a step, the
/// arguments from an Xcode scheme or a script.  Each override rewrites the
/// persisted state and then applies on the next launch, which is the only
/// honest way to test something that only happens at launch.
private struct OnboardingDeveloperSection: View {
    @EnvironmentObject private var onboarding: OnboardingCoordinator
    @State private var note: String?

    /// Fixed width so the buttons line up down the column regardless of label
    /// length, per the repo's alignment rule.
    private let buttonWidth: CGFloat = 150

    var body: some View {
        Section {
            row("Start as a new user",
                "Forgets everything. The next launch runs setup from the top.",
                "Reset Onboarding") {
                onboarding.resetAll()
                UserDefaults.standard.removeObject(forKey: WhatsNew.lastShownKey)
                note = "Reset. Relaunch to see a first run."
            }

            row("Offer the tour again",
                "Leaves setup and the first-open cards alone, and lifts a previous \"never again\".",
                "Replay Tour") {
                onboarding.replayBasics()
                // Re-evaluated on the spot: the offer banner reads the pending
                // list, so without this the panel claims something that only
                // becomes true after a relaunch.
                onboarding.evaluate(vm: AppState.shared.viewModel)
                note = "The basics tour is pending again."
            }

            row("Show the first-open cards again",
                "Clears only the just-in-time hints, without re-running the wizard.",
                "Replay Hints") {
                onboarding.replayJustInTime()
                onboarding.evaluate(vm: AppState.shared.viewModel)
                note = "First-open cards are pending again."
            }

            row("Simulate an upgrade",
                "Marks everything up to 1.1.7 as seen, so only later steps are offered.",
                "As Updater") {
                UserDefaults.standard.set("updater:1.1.7", forKey: OnboardingDebug.Key.cohort)
                note = "Relaunch to arrive as an updater from 1.1.7."
            }

            row("Simulate an existing user",
                "Prior use with no onboarding state: the upgrade-day case, where the tour is offered rather than run.",
                "As Existing") {
                UserDefaults.standard.set("existing", forKey: OnboardingDebug.Key.cohort)
                note = "Relaunch to arrive as an existing user."
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Current cohort: \(String(describing: onboarding.cohort))")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("\(onboarding.pending.count) step\(onboarding.pending.count == 1 ? "" : "s") pending")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if let note {
                    Text(note).font(.caption).foregroundColor(.accentColor)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Label("Onboarding (Developer)", systemImage: "graduationcap")
        }
    }

    private func row(_ title: String,
                     _ detail: String,
                     _ button: String,
                     action: @escaping () -> Void) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                Text(detail).font(.caption).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(button, action: action)
                .frame(width: buttonWidth)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Control Interfaces Settings Tab
//
// Configures the two external control transports (UART and I2C target) that
// expose the full vendor-command surface to an external microcontroller
// (ESP32/STM32/Arduino/SBC).  See control_interfaces_spec.md.
//
// Model notes:
//   • Both interfaces ship disabled and are configured over USB ONLY - an
//     external controller can read but never reconfigure the transport it is
//     talking on, so this page is the one place these get set up.
//   • A SET writes the full 8-byte config and (on success) persists to flash,
//     applying deferred on the device's main loop.  We stage edits in a local
//     draft and commit them with an explicit Apply, so a single flash write
//     covers a whole enable+pins+baud change rather than one per control.
//   • The firmware validates pins/baud/address at apply time and reports the
//     outcome via XPORT.STATUS; we surface that inline.
struct ControlInterfacesSettingsTab: View {
    @ObservedObject private var vm = AppState.shared.viewModel
    @ObservedObject private var linkStatus = AppState.shared.linkStatus

    // Local, editable drafts seeded from the device's live configs.  "Dirty"
    // (Apply enabled) means the draft differs from what the device holds.
    @State private var uartDraft = UartCtrlConfig()
    @State private var i2cDraft = I2cCtrlConfig()

    @State private var uartStatus: (message: String, isError: Bool)?
    @State private var i2cStatus: (message: String, isError: Bool)?
    @State private var uartApplying = false
    @State private var i2cApplying = false

    private var uartDirty: Bool { uartDraft != vm.uartCtrlConfig }
    private var i2cDirty: Bool { i2cDraft != vm.i2cCtrlConfig }

    private var uartWiredOnly: Bool { !linkStatus.isAvailable(VC.XPORT.UART_CONFIG, set: true) }
    private var i2cWiredOnly: Bool { !linkStatus.isAvailable(VC.XPORT.I2C_CONFIG, set: true) }

    var body: some View {
        Form {
            if uartWiredOnly || i2cWiredOnly {
                Section { WiredOnlyCaption() }
            }
            uartSection.disabled(uartWiredOnly)
            i2cSection.disabled(i2cWiredOnly)

            Section {
                Text("Both control interfaces are configured over USB only - an external controller can read the configuration but can never reconfigure or disable the transport it is talking on, so it cannot lock itself out. Settings persist across reboots and survive a factory reset.\n\nUART TX/RX and I2C SDA/SCL must land on GPIOs that carry the matching peripheral mux function; the device validates this when you apply. Fit external pull-ups (2.2k - 4.7k) on the I2C bus.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } footer: {
                if vm.ctrlIfaceStatus.protoVersion != 0 {
                    Text("External control protocol version \(vm.ctrlIfaceStatus.protoVersion).")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .watchesPinMap(vm)
        .onAppear {
            uartDraft = vm.uartCtrlConfig
            i2cDraft = vm.i2cCtrlConfig
            // Refresh live status/config in case another host changed it.
            DispatchQueue.global(qos: .userInitiated).async { vm.fetchControlInterfaces() }
        }
        // Re-seed when the device's live config changes and the user has no
        // pending edits, so an external change doesn't get stranded off-screen.
        .onReceive(vm.$uartCtrlConfig) { newCfg in
            if !uartApplying && uartDraft == vm.uartCtrlConfig { uartDraft = newCfg }
        }
        .onReceive(vm.$i2cCtrlConfig) { newCfg in
            if !i2cApplying && i2cDraft == vm.i2cCtrlConfig { i2cDraft = newCfg }
        }
        // Staged edits belong to the previously selected device - discard them
        // on a switch so Apply can't flash one device's transport config into
        // another. The now-clean drafts adopt the new device's values via the
        // re-seeds above once its config is fetched.
        .onChange(of: vm.selectedDevice) { _ in
            uartDraft = vm.uartCtrlConfig
            i2cDraft = vm.i2cCtrlConfig
            uartStatus = nil
            i2cStatus = nil
        }
    }

    // MARK: UART section

    @ViewBuilder
    private var uartSection: some View {
        Section {
            interfaceHeader(
                title: "Enable UART",
                detail: "Asynchronous 3.3V serial link, fixed 8N1 framing.",
                live: vm.ctrlIfaceStatus.uartLive,
                configEnabled: vm.uartCtrlConfig.enabled,
                isOn: $uartDraft.enabled)

            if uartDraft.enabled {
                pinRow(title: "TX Pin",
                       detail: "GPIO transmitting to the controller's RX.",
                       icon: "arrow.up.right",
                       key: .uart, function: .uartCtrl, role: 0,
                       selection: $uartDraft.txPin, partner: $uartDraft.rxPin)

                pinRow(title: "RX Pin",
                       detail: "GPIO receiving from the controller's TX.",
                       icon: "arrow.down.left",
                       key: .uart, function: .uartCtrl, role: 1,
                       selection: $uartDraft.rxPin, partner: $uartDraft.txPin)

                settingRow(title: "Baud Rate",
                           detail: "9600 - 1000000. Must match the controller.",
                           icon: "speedometer") {
                    Picker("", selection: $uartDraft.baud) {
                        ForEach(UART_CTRL_BAUD_CHOICES, id: \.self) { b in
                            Text(baudLabel(b)).tag(b)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                Toggle(isOn: $uartDraft.notifyEnable) {
                    settingLabel(title: "Push Notifications",
                                 detail: "Stream live parameter/preset/format changes to the controller (type-0x40 frames) instead of polling.",
                                 icon: "dot.radiowaves.left.and.right")
                }
                .toggleStyle(.switch)
            }

            applyRow(applying: uartApplying,
                     dirty: uartDirty,
                     status: uartStatus,
                     apply: applyUart,
                     revert: { uartDraft = vm.uartCtrlConfig; uartStatus = nil })
        } header: {
            Label("UART", systemImage: "cable.connector")
        }
    }

    // MARK: I2C section

    @ViewBuilder
    private var i2cSection: some View {
        Section {
            interfaceHeader(
                title: "Enable I2C Target",
                detail: "Device acts as an I2C slave; the controller is bus master. Poll-only (no async notifications).",
                live: vm.ctrlIfaceStatus.i2cLive,
                configEnabled: vm.i2cCtrlConfig.enabled,
                isOn: $i2cDraft.enabled)

            if i2cDraft.enabled {
                pinRow(title: "SDA Pin",
                       detail: "Serial data line (even GPIO).",
                       icon: "arrow.left.arrow.right",
                       key: .i2c, function: .i2cCtrl, role: 0,
                       selection: $i2cDraft.sdaPin, partner: $i2cDraft.sclPin)

                pinRow(title: "SCL Pin",
                       detail: "Serial clock line (odd GPIO, same instance as SDA).",
                       icon: "clock",
                       key: .i2c, function: .i2cCtrl, role: 1,
                       selection: $i2cDraft.sclPin, partner: $i2cDraft.sdaPin)

                settingRow(title: "Target Address",
                           detail: "7-bit address, 0x08 - 0x77.",
                           icon: "number") {
                    HStack(spacing: 8) {
                        Text(String(format: "0x%02X", i2cDraft.address))
                            .font(.body.monospacedDigit())
                            .frame(width: 44, alignment: .trailing)
                        Stepper("", value: Binding(
                            get: { Int(i2cDraft.address) },
                            set: { i2cDraft.address = UInt8(clamping: $0) }
                        ), in: Int(I2C_CTRL_ADDR_MIN)...Int(I2C_CTRL_ADDR_MAX))
                        .labelsHidden()
                    }
                    .fixedSize()
                }
            }

            applyRow(applying: i2cApplying,
                     dirty: i2cDirty,
                     status: i2cStatus,
                     apply: applyI2c,
                     revert: { i2cDraft = vm.i2cCtrlConfig; i2cStatus = nil })
        } header: {
            Label("I2C", systemImage: "cable.connector")
        }
    }

    // MARK: Row helpers

    /// The header row of an interface section: title, description, a live
    /// status pill (Active / Inactive / Disabled), and the enable switch.  The
    /// pill and switch share the title line; the description and any warning sit
    /// below.  "Inactive" flags the spec's boot-collision case - the stored
    /// config is enabled but the pins clash with the current output wiring, so
    /// the peripheral never came up.
    @ViewBuilder
    private func interfaceHeader(title: String, detail: String, live: Bool,
                                 configEnabled: Bool, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
                if configEnabled && !live {
                    Text("Enabled in flash but not running - its pins likely collide with the current output wiring. Reassign the conflicting pin or move this interface, then apply.")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }
            Spacer()
            statusPill(live: live, configEnabled: configEnabled)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }

    @ViewBuilder
    private func statusPill(live: Bool, configEnabled: Bool) -> some View {
        let (text, color): (String, Color) =
            live ? ("Active", .green)
                 : (configEnabled ? ("Inactive", .orange) : ("Disabled", .secondary))
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.15)))
    }

    /// A left-aligned icon + title + caption label, matching the other
    /// hardware pages.
    @ViewBuilder
    private func settingLabel(title: String, detail: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.body)
                Text(detail)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func settingRow<Control: View>(title: String, detail: String, icon: String,
                                           @ViewBuilder control: () -> Control) -> some View {
        HStack {
            settingLabel(title: title, detail: detail, icon: icon)
            Spacer()
            control()
        }
    }

    @ViewBuilder
    /// A pin row for one role of a two-pin interface.  The draft is enabled
    /// whenever this shows and the apply claims the pins, so held pins are
    /// listed but cannot be picked.  Both pins must come from one hardware
    /// instance (a group in the device's reply): picking a pin of the other
    /// instance moves the partner to that instance's first free pin.
    private func pinRow(title: String, detail: String, icon: String,
                        key: PinAvailKey, function: PinFunction, role: Int,
                        selection: Binding<UInt8>, partner: Binding<UInt8>) -> some View {
        let avail = vm.pinMap.snapshot.avail[key]
        return settingRow(title: title, detail: detail, icon: icon) {
            PinPopUpButton(
                choices: vm.pinChoices(avail, mode: .claim, function: function, role: role,
                                       current: selection.wrappedValue),
                selection: selection.wrappedValue,
                enabled: vm.pinEditUnavailableReason(function) == nil
            ) { pin in
                selection.wrappedValue = pin
                guard let avail, let group = avail.group(of: pin, role: role) else { return }
                let other = 1 - role
                if avail.group(of: partner.wrappedValue, role: other) != group,
                   let seat = avail.freePins(role: other, group: group).first {
                    partner.wrappedValue = seat
                }
            }
            .help(vm.pinEditUnavailableReason(function) ?? "")
            .frame(width: 92)
        }
    }

    /// The shared Apply / Revert control row plus inline status feedback.
    @ViewBuilder
    private func applyRow(applying: Bool, dirty: Bool,
                          status: (message: String, isError: Bool)?,
                          apply: @escaping () -> Void, revert: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            if let status = status, !dirty {
                Image(systemName: status.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundColor(status.isError ? .orange : .green)
                    .font(.caption)
                Text(status.message)
                    .font(.caption)
                    .foregroundColor(status.isError ? .orange : .secondary)
            } else if dirty {
                Text("Unapplied changes")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 8)
            if applying {
                ProgressView().controlSize(.small)
            }
            Button("Revert", action: revert)
                .buttonStyle(.plain)
                .foregroundColor(dirty ? .accentColor : .secondary.opacity(0.5))
                .disabled(!dirty || applying)
            Button("Apply", action: apply)
                .disabled(!dirty || applying || !vm.isDeviceConnected)
        }
    }

    private func baudLabel(_ b: UInt32) -> String {
        b >= 1000 && b % 1000 == 0 ? "\(b / 1000)k" : "\(b)"
    }

    // MARK: Apply

    private func applyUart() {
        let cfg = uartDraft
        uartApplying = true
        uartStatus = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setUartCtrlConfig(cfg)
            let who = status == PIN_CONFIG_PIN_IN_USE
                ? vm.describePinConflict(for: .uartCtrl, pins: [cfg.txPin, cfg.rxPin]) : nil
            DispatchQueue.main.async {
                uartApplying = false
                uartDraft = vm.uartCtrlConfig
                uartStatus = statusMessage(status, iface: "UART", conflict: who)
                vm.refreshPinMap()
            }
        }
    }

    private func applyI2c() {
        let cfg = i2cDraft
        i2cApplying = true
        i2cStatus = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setI2cCtrlConfig(cfg)
            let who = status == PIN_CONFIG_PIN_IN_USE
                ? vm.describePinConflict(for: .i2cCtrl, pins: [cfg.sdaPin, cfg.sclPin]) : nil
            DispatchQueue.main.async {
                i2cApplying = false
                i2cDraft = vm.i2cCtrlConfig
                i2cStatus = statusMessage(status, iface: "I2C", conflict: who)
                vm.refreshPinMap()
            }
        }
    }

    /// Map a PIN_CONFIG_* apply outcome into inline feedback.
    private func statusMessage(_ status: UInt8, iface: String, conflict: String? = nil) -> (String, Bool) {
        switch status {
        case PIN_CONFIG_SUCCESS:        return ("\(iface) configuration applied and saved", false)
        case PIN_CONFIG_INVALID_PIN:    return ("A pin is out of range or lacks the required \(iface) mux function", true)
        case PIN_CONFIG_PIN_IN_USE:
            return (conflict ?? "A pin is already claimed by another output or interface", true)
        case PIN_CONFIG_INVALID_PARAM:
            return (iface == "UART"
                    ? "Baud rate is out of range (9600 - 1000000)"
                    : "Address is out of range (0x08 - 0x77)", true)
        default:                        return ("Failed to apply \(iface) configuration", true)
        }
    }
}

// MARK: - Control Surfaces Settings Tab
//
// User-wired physical controls (buttons, switches, pots, encoders, indicator
// LEDs) on spare GPIOs, each bound to one firmware parameter.  The whole picker
// is built from the device-served capability tables (`vm.csCaps` +
// `vm.csNounDescs`), never from hardcoded lists, so a future firmware's new
// component types / parameters appear with no app change (spec §4).  Each of
// the sixteen slots (capability format v2) edits a local draft; Apply sends the
// 24-byte binding and polls the deferred-apply outcome back.  Buttons can carry
// a press gesture (event) and many nouns address a channel/band (target/index).
// See control_surfaces_spec.md.

/// A borderless, left-aligned single-line text field for use inside a grouped
/// Form.  A grouped Form on macOS force-right-aligns any SwiftUI TextField's
/// text and prompt (it styles the field as the row's trailing "value" column;
/// .multilineTextAlignment / .fixedSize have no effect), so this drops to
/// AppKit where NSTextField keeps its natural left alignment.
struct LeftAlignedTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var onCommit: () -> Void = {}

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .boldSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .headline).pointSize)
        field.alignment = .left
        field.lineBreakMode = .byTruncatingTail
        field.cell?.sendsActionOnEndEditing = false
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        // Don't stomp the field (and the cursor) mid-edit; the binding is fed
        // keystroke-by-keystroke from the delegate while editing.
        if field.currentEditor() == nil, field.stringValue != text {
            field.stringValue = text
        }
        field.placeholderString = placeholder
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: LeftAlignedTextField
        private var clickMonitor: Any?
        init(_ parent: LeftAlignedTextField) { self.parent = parent }

        deinit { removeClickMonitor() }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        // A grouped SwiftUI Form doesn't move first-responder off an embedded
        // NSTextField when the user clicks static content or another row, so
        // controlTextDidEndEditing (and thus the commit) would never fire on a
        // click "around" the field.  While editing, watch for a mouse-down
        // outside the field and resign first-responder, which ends editing.
        func controlTextDidBeginEditing(_ notification: Notification) {
            guard clickMonitor == nil, let field = notification.object as? NSTextField else { return }
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak field] event in
                guard let field = field, let window = field.window, event.window == window else { return event }
                let pointInField = field.convert(event.locationInWindow, from: nil)
                if !field.bounds.contains(pointInField) {
                    // Defer to the next runloop pass so the click still lands on
                    // whatever was clicked; only resign if this field is still the
                    // one being edited (a click onto another field already ended
                    // our editing through the normal path).
                    DispatchQueue.main.async {
                        if field.currentEditor() != nil { window.makeFirstResponder(nil) }
                    }
                }
                return event
            }
        }

        // Fires on Enter and on losing focus - commit in both cases.
        func controlTextDidEndEditing(_ notification: Notification) {
            removeClickMonitor()
            parent.onCommit()
        }

        private func removeClickMonitor() {
            if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        }
    }
}

struct ControlSurfacesSettingsTab: View {
    @ObservedObject private var vm = AppState.shared.viewModel
    @ObservedObject private var linkStatus = AppState.shared.linkStatus

    /// Every binding write is refused over Wi-Fi.
    private var bindingWiredOnly: Bool { !linkStatus.isAvailable(VC.CS.BINDING, set: true) }

    // Local, editable drafts seeded from the device's live bindings.  A slot is
    // "dirty" (Apply enabled) when its draft differs from the live binding.
    @State private var drafts: [CsBinding] = Array(repeating: CsBinding(), count: CS_MAX_BINDINGS)
    @State private var slotMessages: [Int: (message: String, isError: Bool)] = [:]
    @State private var applyingSlot: Int? = nil

    // Cards start collapsed so the list reads as an at-a-glance overview; a
    // newly added control opens for editing.  Collapse state is per-visit.
    @State private var expandedSlots: Set<Int> = []

    // IR remote command sub-slots (device-global; shown under the receiver
    // card).  `irDrafts` mirrors `vm.csIrCommands` for local editing; the learn
    // flow captures a protocol+code into the draft being edited.
    @State private var irDrafts: [IrCommand] = Array(repeating: IrCommand(), count: CS_MAX_IR_COMMANDS)
    @State private var applyingSub: Int? = nil
    @State private var subMessages: [Int: (message: String, isError: Bool)] = [:]
    @State private var learningSub: Int? = nil
    @State private var learnMessage: String? = nil
    // Remote-button cards start collapsed to an at-a-glance list; a newly added
    // one opens for editing (mirrors the component cards' `expandedSlots`).
    @State private var expandedSubs: Set<Int> = []

    // Target groups and macros (caps v9), device-global like the bindings and
    // covered by the same Apply / Save / Revert.  Both mirror their vm tables
    // for local editing, exactly as `drafts` and `irDrafts` do.  A macro's name
    // lives inside its draft rather than in a separate buffer: unlike a slot
    // name (which persists immediately) it is part of the macro's own record.
    @State private var groupDrafts: [CsGroup] = Array(repeating: CsGroup(), count: CS_MAX_GROUPS)
    @State private var macroDrafts: [CsMacro] = Array(repeating: CsMacro(), count: CS_MAX_MACROS)
    @State private var expandedGroups: Set<Int> = []
    @State private var expandedMacros: Set<Int> = []
    @State private var applyingGroup: Int? = nil
    @State private var applyingMacro: Int? = nil
    @State private var groupMessages: [Int: (message: String, isError: Bool)] = [:]
    @State private var macroMessages: [Int: (message: String, isError: Bool)] = [:]

    // User-given names, shown in the card header so collapsed cards are
    // tellable apart.  Names are device-persistent (spec §3.4), read into
    // `vm.csNames`; this is a local editing buffer committed on submit / close
    // so a keystroke doesn't trigger a blocking device write.  A slot with no
    // buffered edit shows the live device name.
    @State private var nameEdits: [Int: String] = [:]
    // One-time migration of the old app-side names (UserDefaults) onto the
    // device the first time a v3 device that supports device names connects.
    @State private var didMigrateLegacyNames = false
    private static let legacyNamesKey = "controlSurfaceSlotNames"

    // Save/Revert for the Apply/Save/Revert preview model (spec §3.5) lives on
    // the Settings window's shared save bar; the coordinator holds the in-flight
    // flag every deferred CS operation serializes on.
    @ObservedObject private var coordinator = SettingsSaveCoordinator.shared

    /// Which of the three Control pages this instance renders.  One struct, like
    /// `HardwareSettingsTab`: the group and macro editors lean on the same
    /// caps-driven noun / action / target / operand pickers the binding editor
    /// uses, and splitting them into separate views would mean duplicating that
    /// machinery or hoisting it somewhere artificial.  Separate pages also give
    /// each list a sidebar of its own, so the three card lists stop being
    /// siblings in one flattened Form.
    enum Page { case controls, groups, macros, aux }
    var section: Page = .controls

    /// Number of binding slots the device exposes (falls back to the wire max).
    private var slotCount: Int {
        let n = Int(vm.csCaps.maxBindings)
        return n > 0 ? min(n, CS_MAX_BINDINGS) : CS_MAX_BINDINGS
    }

    /// Shared placeholder for the group and macro pages while the device has
    /// not served its capability tables yet.
    @ViewBuilder
    private var awaitingCapsSection: some View {
        if vm.isDeviceConnected {
            Section {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading control-surface capabilities from the device...")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
        } else {
            disconnectedSection
        }
    }

    /// The Channel Groups page.
    @ViewBuilder
    private var groupsPage: some View {
        if vm.csCaps.types.isEmpty {
            awaitingCapsSection
        } else {
            groupsSection
            Section {
                Text("A group is a named set of channels one control can drive as a unit: mute a zone, trim a stereo pair, light an LED when any member clips. Turn on \"Address a Group\" in a control, or in a macro step, to use one.\n\nRelative moves (an encoder, a button) step every member from its own value, so the balance between them survives. A knob moves the group's average and keeps those offsets unless \"Match Members Exactly\" is on.\n\nGroups are stored on the device alongside the controls and share their Save and Revert.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    /// The Macros page.
    @ViewBuilder
    private var macrosPage: some View {
        if vm.csCaps.types.isEmpty {
            awaitingCapsSection
        } else {
            macrosSection
            Section {
                Text("A macro runs a short sequence of changes from a single press: select an input and load a preset, switch monitors, mute after a delay. Bind a button, switch, or remote key to \"Macro\" to fire one.\n\nEach step can wait before it runs, and can address a channel group. One macro runs at a time - firing another cancels the first at its current step.\n\nMacros are stored on the device alongside the controls and share their Save and Revert.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    var body: some View {
        Form {
            switch section {
            case .controls: controlsPage
            case .groups:   groupsPage
            case .macros:   macrosPage
            case .aux:      auxPage
            }
        }
        .formStyle(.grouped)
        // Pin answers for every open card, and for the slot a new control lands in.
        .watchesCsSlots(vm, expandedSlots.union(firstFreeSlot.map { [$0] } ?? []))
        // No save bar here: the unsaved-changes bar is the Settings window's
        // shared one (SettingsSaveBar), which folds `csDirty` in with the global
        // and output-config edits so only ever one bar is stacked at the bottom.
        .onAppear {
            seedDrafts()
            // One page owns the load.  All three render from the same vm tables
            // and all three seed drafts, but re-reading caps, 53 noun
            // descriptors, 16 bindings, 16 names, 16 IR commands, 8 groups and
            // 8 macros on every hop between sidebar pages would be pure cost.
            if section == .controls {
                DispatchQueue.global(qos: .userInitiated).async { vm.fetchControlSurfaces() }
            }
        }
        // A shared-bar Revert restores the stored config on the device; re-seed
        // the drafts (and drop stale name edits / status messages) from it.
        .onChange(of: coordinator.csReloadToken) { _ in
            seedDrafts()
            nameEdits.removeAll()
            slotMessages.removeAll()
        }
        // Re-seed a slot when its live binding changes and the user has no
        // pending edits for it, so an external change never strands a draft.
        .onReceive(vm.$csBindings) { newBindings in
            for slot in 0..<min(drafts.count, newBindings.count) {
                if applyingSlot != slot && drafts[slot] == vm.csBindings[slot] {
                    drafts[slot] = newBindings[slot]
                }
            }
        }
        // Once the device names arrive, migrate any legacy app-side names.
        // Controls page only: the guard flag is per-instance @State, so letting
        // all three pages run it would attempt the migration three times.
        .onReceive(vm.$csNames) { _ in
            if section == .controls { migrateLegacyNamesIfNeeded() }
        }
        // Re-seed an IR command draft when its live value changes and there is
        // no pending edit for it (mirror of the binding re-seed above).
        .onReceive(vm.$csIrCommands) { newCmds in
            for sub in 0..<min(irDrafts.count, newCmds.count) {
                if applyingSub != sub && learningSub != sub && irDrafts[sub] == vm.csIrCommands[sub] {
                    irDrafts[sub] = newCmds[sub]
                }
            }
        }
        // Re-seed group and macro drafts the same way: follow the device unless
        // this slot has an edit staged against it.
        .onReceive(vm.$csGroups) { newGroups in
            for g in 0..<min(groupDrafts.count, newGroups.count) {
                if applyingGroup != g && groupDrafts[g] == vm.csGroups[g] { groupDrafts[g] = newGroups[g] }
            }
        }
        .onReceive(vm.$csMacros) { newMacros in
            for m in 0..<min(macroDrafts.count, newMacros.count) {
                if applyingMacro != m && macroDrafts[m] == vm.csMacros[m] { macroDrafts[m] = newMacros[m] }
            }
        }
        // Staged edits belong to the previously selected device - discard them
        // on a switch so Apply can't push one device's bindings, names, or IR
        // commands onto another. The clean drafts then follow the new device's
        // fetched state via the re-seeds above.
        .onChange(of: vm.selectedDevice) { _ in
            seedDrafts()
            slotMessages = [:]
            subMessages = [:]
            groupMessages = [:]
            macroMessages = [:]
            nameEdits = [:]
            // Drop the learn without a device round-trip - the arm belonged to
            // the device we just left.
            endLearn()
            learnMessage = nil
        }
        // A learn waits for a button press with no deadline, and the shared save
        // bar is reachable from every page - so leaving while armed would let a
        // Save/Revert onto the same status channel (spec §3.2). Applies need no
        // such handling: they are bounded and release their own claim.
        .onDisappear { if section == .controls { cancelLearn() } }
        // Which page the panel has on screen is runtime state with no
        // notification behind it (a bound control or the cycle timer moves it),
        // so the live marker in the page list has to be read.  Restarts only
        // when `displayStatusPollSlot` flips, and that is nil unless an open
        // display card is actually showing the marker - one 8-byte GET a second
        // while the user looks at it, and nothing at all otherwise.
        .task(id: displayStatusPollSlot) {
            guard displayStatusPollSlot != nil else { return }
            while !Task.isCancelled {
                await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .utility).async {
                        vm.fetchCsDisplayStatus()
                        cont.resume()
                    }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    /// The display slot whose live page marker is on screen, or nil when
    /// nobody is looking - the gate on the poll above.
    private var displayStatusPollSlot: Int? {
        guard section == .controls, vm.isDeviceConnected, vm.csDisplaySupported,
              let slot = vm.csDisplaySlot, expandedSlots.contains(slot),
              drafts.indices.contains(slot), drafts[slot].isConfigured else { return nil }
        return slot
    }

    /// The Control Surfaces page: the wired components themselves.
    @ViewBuilder
    private var controlsPage: some View {
            if vm.csCaps.types.isEmpty {
                // No capability tables yet: either the device is still being
                // read, or there is no device to read.  The picker UI is built
                // entirely from device-served tables, so without them the page
                // can only explain itself.
                if vm.isDeviceConnected {
                    Section {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Reading control-surface capabilities from the device...")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                } else {
                    disconnectedSection
                }
            } else {
                if visibleSlots.isEmpty {
                    // The empty state carries its own Add Control button.
                    emptyStateSection
                } else {
                    ForEach(cardIDs("control", visibleSlots)) { key in
                        slotSection(key.index)
                    }
                    addSection
                }
            }

            Section {
                Text("Wire push buttons, toggle switches, potentiometers, rotary encoders, indicator LEDs, and an IR remote receiver to spare GPIOs and bind each to a device function. Buttons and switches wire between the GPIO and GND (internal pull-up); pots use an ADC-capable pin between 3V3 and GND; encoders use two GPIOs with the common wired to GND. LEDs drive active-high by default. An IR receiver module's OUT pin connects to any GPIO, and its remote buttons are learned by pressing them at the device.\n\nThis wiring is a board-level setting: it is stored on the device, survives preset changes, and survives a factory reset. Changes take effect immediately as a live preview; use Save to Device to keep them across a reboot, or Revert to discard them.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } footer: {
                if vm.csCaps.capsVersion != 0 {
                    Text("Control-surface capability version \(vm.csCaps.capsVersion).")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
    }

    private func seedDrafts() {
        var seeded = Array(repeating: CsBinding(), count: CS_MAX_BINDINGS)
        for slot in 0..<min(CS_MAX_BINDINGS, vm.csBindings.count) {
            seeded[slot] = vm.csBindings[slot]
        }
        drafts = seeded
        var seededIr = Array(repeating: IrCommand(), count: CS_MAX_IR_COMMANDS)
        for sub in 0..<min(CS_MAX_IR_COMMANDS, vm.csIrCommands.count) {
            seededIr[sub] = vm.csIrCommands[sub]
        }
        irDrafts = seededIr
        var seededGroups = Array(repeating: CsGroup(), count: CS_MAX_GROUPS)
        for g in 0..<min(CS_MAX_GROUPS, vm.csGroups.count) { seededGroups[g] = vm.csGroups[g] }
        groupDrafts = seededGroups
        var seededMacros = Array(repeating: CsMacro(), count: CS_MAX_MACROS)
        for m in 0..<min(CS_MAX_MACROS, vm.csMacros.count) { seededMacros[m] = vm.csMacros[m] }
        macroDrafts = seededMacros
    }

    // MARK: Custom names (device-persistent; spec §3.4)

    /// The name shown for a slot: a pending local edit, else the live device name.
    private func slotName(_ slot: Int) -> String {
        if let edit = nameEdits[slot] { return edit }
        return slot < vm.csNames.count ? vm.csNames[slot] : ""
    }

    /// Editable name for a slot; stages keystrokes locally.  A name edit is
    /// staged like a binding edit (not pushed on Enter): it marks the card
    /// Pending and Apply pushes it live (spec §3.4/§3.5).
    private func nameBinding(_ slot: Int) -> Binding<String> {
        Binding(
            get: { slotName(slot) },
            set: { nameEdits[slot] = $0 })
    }

    /// The staged (unapplied) name for a slot: a local edit that differs from
    /// the live device name, or nil when there is no pending rename.  Editing
    /// stages the name; Apply is what pushes it to the device.
    private func stagedName(_ slot: Int) -> String? {
        guard let edited = nameEdits[slot] else { return nil }
        let live = slot < vm.csNames.count ? vm.csNames[slot] : ""
        return edited == live ? nil : edited
    }

    /// The card's own unapplied edits: a binding edit or a staged rename.
    /// Drives the receiver's Apply/Revert row (its Apply pushes exactly these).
    private func slotSelfDirty(_ slot: Int) -> Bool {
        drafts[slot] != vm.csBindings[slot] || stagedName(slot) != nil
    }

    /// Unapplied edits to any learned remote button.  IR commands are device-
    /// global and edited inside the IR receiver card, so a change to one counts
    /// as pending work on that component.
    private var anyIrCommandDirty: Bool {
        (0..<maxSubs).contains { sub in
            guard sub < irDrafts.count, sub < vm.csIrCommands.count else { return false }
            let d = irDrafts[sub], live = vm.csIrCommands[sub]
            // A learned draft that differs, or a cleared draft over a live one.
            // A freshly-added, not-yet-learned button has nothing to apply, so
            // it doesn't count until a code is learned.
            return d != live && (d.isConfigured || live.isConfigured)
        }
    }

    /// True when the card should read Pending: its own edits, or - for the IR
    /// receiver - an unapplied edit to a remote button nested inside it.
    private func slotDirty(_ slot: Int) -> Bool {
        slotSelfDirty(slot) || (Int(drafts[slot].type) == CS_TYPE_IR && anyIrCommandDirty)
    }

    /// Push any legacy app-side names (old UserDefaults store) onto the device
    /// once, for slots the device hasn't named yet, then retire the local store.
    private func migrateLegacyNamesIfNeeded() {
        guard !didMigrateLegacyNames, vm.controlSurfacesSupported else { return }
        didMigrateLegacyNames = true
        guard let stored = UserDefaults.standard.dictionary(forKey: Self.legacyNamesKey) as? [String: String],
              !stored.isEmpty else { return }
        // Bind the migration to the device that triggered it. On a mid-flow
        // device switch, abort BEFORE retiring the local store and re-arm so
        // a later connect retries - and never csSave() the other device.
        let generation = vm.transport.generation
        DispatchQueue.global(qos: .userInitiated).async {
            func abortAndRearm() {
                DispatchQueue.main.async { didMigrateLegacyNames = false }
            }
            // Names are now part of the live preview (spec 3.4), so a bare SET
            // no longer reaches flash.  Only persist the migration if the device
            // was clean to begin with, so we don't silently commit a prior
            // session's unsaved changes.
            let wasClean = !vm.csStatus.dirty
            var wrote = false
            for (key, name) in stored {
                guard let slot = Int(key), slot >= 0, slot < CS_MAX_BINDINGS, !name.isEmpty else { continue }
                guard vm.transport.generation == generation else { return abortAndRearm() }
                let live = slot < vm.csNames.count ? vm.csNames[slot] : ""
                if live.isEmpty { _ = vm.setCsName(slot: slot, name: name); wrote = true }
            }
            guard vm.transport.generation == generation else { return abortAndRearm() }
            UserDefaults.standard.removeObject(forKey: Self.legacyNamesKey)
            // Persist the migrated names so they stick across a reboot, matching
            // the pre-preview behavior where a name SET wrote flash directly.
            if wrote && wasClean { _ = vm.csSave() }
        }
    }

    private func toggleExpanded(_ slot: Int) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            if expandedSlots.contains(slot) { expandedSlots.remove(slot) }
            else { expandedSlots.insert(slot) }
        }
    }

    // MARK: Add / remove

    /// Identity for one card in the three card lists on this page (controls,
    /// groups, macros).  They are sibling `ForEach`es whose data are all slot
    /// indices, and `.formStyle(.grouped)` flattens every `Section` they emit
    /// into one list: with a bare `id: \.self` control 0, group 0 and macro 0
    /// all present identity 0, and the list happily matches a macro card to a
    /// group card's row - which is what puts a newly added macro inside the
    /// groups. Prefixing the kind keeps the three namespaces apart.
    private struct CsCardID: Identifiable, Hashable {
        let kind: String
        let index: Int
        var id: String { "\(kind)-\(index)" }
    }

    private func cardIDs(_ kind: String, _ indices: [Int]) -> [CsCardID] {
        indices.map { CsCardID(kind: kind, index: $0) }
    }

    /// Slots that currently hold a control (edited draft or live on the device),
    /// shown as cards.  Empty slots are hidden until "Add a Control" fills one.
    /// Aux outputs are binding slots too, but they get the Auxiliary Outputs
    /// page to themselves so each slot appears exactly once.
    private var visibleSlots: [Int] {
        (0..<slotCount).filter {
            (drafts[$0].isConfigured || vm.csBindings[$0].isConfigured)
                && (isAuxSlot($0) == (section == .aux))
        }
    }

    /// The lowest slot with neither a draft nor a live binding, or nil when full.
    private var firstFreeSlot: Int? {
        (0..<slotCount).first { !drafts[$0].isConfigured && !vm.csBindings[$0].isConfigured }
    }

    /// Placeholder while no device is connected.  Everything on this page is
    /// device-served (capability tables) and device-stored (bindings), so
    /// there is nothing to edit offline.
    @ViewBuilder
    private var disconnectedSection: some View {
        Section {
            VStack(spacing: 10) {
                Image(systemName: "cable.connector.slash")
                    .font(.system(size: 28))
                    .foregroundColor(.secondary)
                VStack(spacing: 3) {
                    Text("No Device Connected")
                        .font(.headline)
                    Text("Control surfaces are stored on the device. Connect a DSPi to view and configure its wired controls.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        }
    }

    @ViewBuilder
    private var emptyStateSection: some View {
        Section {
            VStack(spacing: 14) {
                // A hint of what can be wired up: one badge per component type.
                HStack(spacing: 10) {
                    ForEach(realTypes.filter { !isAuxType($0) }, id: \.self) { t in
                        csTypeBadge(t, size: 28)
                    }
                }
                VStack(spacing: 3) {
                    Text("No Controls Configured")
                        .font(.headline)
                    Text("Wire a button, switch, knob, encoder, or LED to a spare GPIO and bind it to a device function.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
                addMenu(prominent: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        }
    }

    @ViewBuilder
    private var addSection: some View {
        Section {
            HStack {
                addMenu(prominent: false)
                Spacer()
                if firstFreeSlot == nil {
                    Text("All \(slotCount) control slots are in use.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    // MARK: Auxiliary outputs (caps v18; aux spec §1)
    //
    // An auxiliary output is a component in a binding slot (CS_TYPE_AUX_OUT
    // on/off, CS_TYPE_AUX_PWM dimmable) that owns its GPIO, so this page is
    // the ordinary control card list filtered to those two types.  The pin,
    // boot behaviour and delays are the binding, under the shared Apply /
    // Save / Revert; the live on/off flag and level apply instantly and are
    // never written to flash on change.

    private func isAuxType(_ type: Int) -> Bool {
        type == CS_TYPE_AUX_OUT || type == CS_TYPE_AUX_PWM
    }

    /// True when the slot holds an aux output, staged or live.
    private func isAuxSlot(_ slot: Int) -> Bool {
        isAuxType(Int(drafts[slot].type)) || isAuxType(Int(vm.csBindings[slot].type))
    }

    private var auxTypes: [Int] { realTypes.filter { isAuxType($0) } }

    /// Component types the card's badge menu may switch a slot to.  An aux
    /// slot stays an aux output (the other kind), and a control never becomes
    /// one: the two lists live on different pages.
    private func typeMenuTypes(forSlot slot: Int) -> [Int] {
        isAuxSlot(slot) ? auxTypes : realTypes.filter { !isAuxType($0) }
    }

    /// Binding slots pointed at this aux output through either noun.
    private func controlsDrivingAux(_ slot: Int) -> [Int] {
        (0..<slotCount).filter {
            let b = drafts[$0]
            guard b.isConfigured, Int(b.target) == slot, b.flags & CS_FLAG_GROUP == 0 else { return false }
            return Int(b.noun) == CS_NOUN_AUX || Int(b.noun) == CS_NOUN_AUX_LEVEL
        }
    }

    private func irCommandsDrivingAux(_ slot: Int) -> Int {
        guard vm.csIrSupported else { return 0 }
        return (0..<min(Int(vm.csCaps.maxIrCommands), CS_MAX_IR_COMMANDS)).filter {
            let c = vm.csIrCommands[$0]
            guard c.isConfigured, Int(c.target) == slot, c.flags & CS_FLAG_GROUP == 0 else { return false }
            return Int(c.noun) == CS_NOUN_AUX || Int(c.noun) == CS_NOUN_AUX_LEVEL
        }.count
    }

    private func macrosDrivingAux(_ slot: Int) -> [Int] {
        (0..<vm.csMacroCount).filter { m in
            vm.csMacros[m].steps.contains { st in
                st.isConfigured && !st.isGrouped && Int(st.target) == slot
                    && (Int(st.noun) == CS_NOUN_AUX || Int(st.noun) == CS_NOUN_AUX_LEVEL)
            }
        }
    }

    @ViewBuilder
    private var auxPage: some View {
        if vm.csCaps.types.isEmpty {
            awaitingCapsSection
        } else {
            if visibleSlots.isEmpty {
                Section {
                    VStack(spacing: 14) {
                        HStack(spacing: 10) {
                            ForEach(auxTypes, id: \.self) { t in csTypeBadge(t, size: 28) }
                        }
                        VStack(spacing: 3) {
                            Text("No Auxiliary Outputs Set Up")
                                .font(.headline)
                            Text("Put a relay, lamp or fan on a spare GPIO, then point a button, knob or remote key at it from the Control Surfaces page.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 340)
                        }
                        addAuxMenu(prominent: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
            } else {
                ForEach(cardIDs("aux", visibleSlots)) { key in
                    slotSection(key.index)
                }
                Section {
                    HStack {
                        addAuxMenu(prominent: false)
                        Spacer()
                        if firstFreeSlot == nil {
                            Text("All \(slotCount) control slots are in use.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            Section {
                Text("An auxiliary output is a GPIO the DSPi switches or dims for you and never reads itself: it changes nothing about the sound. It exists so a button, knob, remote key or macro can drive something the device knows nothing about - an amplifier trigger, a speaker relay, a panel lamp, a fan.\n\nAn on/off output follows its switch. A dimmable output follows its switch and its level, so one button and one knob can share a lamp. Turn on \"Active-Low Output\" for the relay and opto-isolator boards that switch when the pin goes low.\n\nA GPIO is a 3.3 V pin good for a few milliamps. Anything real needs a MOSFET, a transistor with a flyback diode, or an opto-isolated relay module in between, and a dimmed load should have its own supply so its switching noise stays out of the DAC.\n\nSwitching an output is instant and never writes to flash. The pin, name and power-on behaviour are stored on the device alongside the controls and share their Save and Revert.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    /// The "Add Output" menu: one entry per aux kind, creating its card in the
    /// first free slot exactly as "Add Control" does.
    @ViewBuilder
    private func addAuxMenu(prominent: Bool) -> some View {
        let menu = Menu {
            ForEach(auxTypes, id: \.self) { t in
                Button { addControl(type: t) } label: {
                    Label(typeName(t), systemImage: typeIcon(t))
                }
            }
        } label: {
            Label("Add Output", systemImage: "plus")
        }
        .menuStyle(.button)
        .fixedSize()
        .disabled(firstFreeSlot == nil || !vm.isDeviceConnected || bindingWiredOnly)
        .help(bindingWiredOnly ? DeviceLinkStatus.wiredOnlyHelp : "")

        if prominent {
            menu.buttonStyle(.borderedProminent).controlSize(.regular)
        } else {
            menu.controlSize(.regular)
        }
    }

    /// The live switch and (for a dimmable output) level.  Both apply the
    /// moment they are touched and only exist while the output is running, so
    /// a slot that has not been applied yet, or is down on a pin conflict,
    /// shows them disabled.
    @ViewBuilder
    private func auxLiveRows(_ slot: Int) -> some View {
        let live = vm.csBindings[slot].isConfigured && vm.csStatus.isSlotActive(slot)
        settingRow(title: "Output",
                   detail: live ? "Switches the pin now. Instant, and never written to flash."
                                : "Apply the output first; the switch works once it is running.",
                   icon: "power") {
            Toggle("", isOn: Binding(
                get: { vm.csAuxState.indices.contains(slot) && vm.csAuxState[slot] },
                set: { vm.setCsAuxState(slot, on: $0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(!live || !vm.isDeviceConnected)
        }
        if Int(drafts[slot].type) == CS_TYPE_AUX_PWM {
            let pct = vm.csAuxLevel.indices.contains(slot) ? Double(vm.csAuxLevel[slot]) / 256.0 : 0
            settingRow(title: "Level",
                       detail: "How bright or fast the load runs while the output is on.",
                       icon: "sun.max") {
                HStack(spacing: 8) {
                    Slider(value: Binding(
                        get: { pct },
                        set: { vm.setCsAuxLevel(slot, percent: Float($0)) }),
                           in: 0...100)
                        .frame(width: 160)
                    Text("\(Int(pct.rounded()))%")
                        .font(.body.monospacedDigit())
                        .frame(width: 38, alignment: .trailing)
                }
                .disabled(!live || !vm.isDeviceConnected)
            }
        }
    }

    private func extrasBinding(_ slot: Int, _ mask: UInt8) -> Binding<Bool> {
        Binding(
            get: { drafts[slot].extras & mask != 0 },
            set: { on in
                var nb = drafts[slot]
                if on { nb.extras |= mask } else { nb.extras &= ~mask }
                drafts[slot] = nb
            })
    }

    /// Dimmable-output extras: the duty ceiling (the same wire field a PWM LED
    /// uses) and the curve.
    @ViewBuilder
    private func auxPwmRows(_ slot: Int) -> some View {
        settingRow(title: "Level Limit",
                   detail: "Cap on the output's duty as a share of full. Everything below the cap scales with it.",
                   icon: "sun.min") {
            ValueField(label: "%",
                       value: Float(drafts[slot].baseBright == 0 ? CS_LED_BRIGHT_MAX
                                                                : drafts[slot].baseBright),
                       width: 48, scrollStep: 5, minValue: 1, maxDecimals: 0) { v in
                var nb = drafts[slot]
                nb.baseBright = UInt8(min(Float(CS_LED_BRIGHT_MAX), max(1, v.rounded())))
                drafts[slot] = nb
            }
        }
        settingRow(title: "Linear Response",
                   detail: "Off: the level follows the eye's curve, right for a lamp. On: duty is proportional to the level, right for a fan or heater.",
                   icon: "chart.line.uptrend.xyaxis") {
            Toggle("", isOn: extrasBinding(slot, CS_AUX_X_LINEAR))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
    }

    /// Power-on behaviour, carried in the binding's extras and boot level.
    @ViewBuilder
    private func auxBootRows(_ slot: Int) -> some View {
        let b = drafts[slot]
        let saved = b.extras & CS_AUX_X_BOOT_SAVED != 0
        settingRow(title: "At Power-On",
                   detail: "What this output does when the device starts up.",
                   icon: "bolt") {
            Picker("", selection: extrasBinding(slot, CS_AUX_X_BOOT_SAVED)) {
                Text("Fixed").tag(false)
                Text("As Last Saved").tag(true)
            }
            .labelsHidden()
            .fixedSize()
        }
        if saved {
            Text("Saving takes a copy of the switch and level as they are at that moment, and the output comes back that way after a restart. Changing them afterwards does not move the stored values until the next save.")
                .font(.caption2)
                .foregroundColor(.secondary)
        } else {
            settingRow(title: "Starts On",
                       detail: "Leave this off for anything that should never wake with the device, such as an amplifier trigger.",
                       icon: "power") {
                Toggle("", isOn: extrasBinding(slot, CS_AUX_X_BOOT_ON))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            if Int(b.type) == CS_TYPE_AUX_PWM {
                settingRow(title: "Starting Level",
                           detail: "The level this output comes up at.",
                           icon: "gauge.with.dots.needle.bottom.50percent") {
                    HStack(spacing: 8) {
                        Slider(value: Binding(
                            get: { Double(drafts[slot].value) / 256.0 },
                            set: { drafts[slot].value = Int16(min(Double(CS_AUX_LEVEL_MAX_Q8), max(0, ($0 * 256).rounded()))) }),
                               in: 0...100)
                            .frame(width: 160)
                        Text("\(Int((Double(b.value) / 256.0).rounded()))%")
                            .font(.body.monospacedDigit())
                            .frame(width: 38, alignment: .trailing)
                    }
                }
            }
        }
    }

    /// What drives this output.  A freshly added output does nothing until a
    /// control points at it, which is the one thing people get wrong, so the
    /// card says so outright.
    @ViewBuilder
    private func auxDriverRows(_ slot: Int) -> some View {
        let drivers = controlsDrivingAux(slot)
        let remotes = irCommandsDrivingAux(slot)
        let macros = macrosDrivingAux(slot)
        let pwm = Int(drafts[slot].type) == CS_TYPE_AUX_PWM
        VStack(alignment: .leading, spacing: 6) {
            settingLabel(title: "Driven By",
                         detail: "Controls on the Control Surfaces page, remote keys and macros pointed at this output.",
                         icon: "link")
            if drivers.isEmpty && remotes == 0 && macros.isEmpty {
                Text(pwm ? "Nothing yet. Add a button on \"Aux Switch\" or an encoder or fader on \"Aux Level\" and point it at this output."
                         : "Nothing yet. Add a button or switch on \"Aux Switch\" and point it at this output.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else {
                ForEach(drivers, id: \.self) { s in
                    let b = vm.csBindings[s]
                    HStack(spacing: 6) {
                        Image(systemName: typeIcon(Int(b.type)))
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .frame(width: 14)
                        Text(slotName(s).isEmpty ? typeName(Int(b.type)) : slotName(s))
                            .font(.caption2)
                        Text("- \(actionName(Int(b.action), noun: Int(b.noun))) on \(nounName(Int(b.noun), forType: Int(b.type)))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                if remotes > 0 || !macros.isEmpty {
                    Text(auxOtherUsersSummary(remotes: remotes, macros: macros))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// "Also driven by 2 remote keys and the macro Movie Night." - the two other
    /// things that can move an output, which the binding list above cannot show.
    private func auxOtherUsersSummary(remotes: Int, macros: [Int]) -> String {
        var parts: [String] = []
        if remotes > 0 {
            parts.append("\(remotes) remote key\(remotes == 1 ? "" : "s")")
        }
        if !macros.isEmpty {
            parts.append("the macro\(macros.count == 1 ? "" : "s") " + macros.map { vm.csMacroName($0) }.joined(separator: ", "))
        }
        return "Also driven by " + parts.joined(separator: " and ") + "."
    }

    /// Targets a picker may offer for `nd`.  Channel kinds are 0..<targetCount;
    /// the aux kind is the binding slots holding an aux output on the device (a
    /// dimmable one for the level noun), which is what the firmware accepts.
    private func targetChoices(_ nd: CsNounDesc, noun: Int) -> [Int] {
        guard nd.targetKind == CS_TARGET_AUX else { return Array(0..<Int(nd.targetCount)) }
        return (0..<min(Int(nd.targetCount), slotCount)).filter { s in
            let t = Int(vm.csBindings[s].type)
            return noun == CS_NOUN_AUX_LEVEL ? t == CS_TYPE_AUX_PWM : isAuxType(t)
        }
    }

    // MARK: Target groups (caps v9; groups+macros spec §1.1)

    /// Group slots holding a group, or with one staged.  Empty slots stay
    /// hidden behind "Add a Group", mirroring the control cards.
    /// Whether a group slot is occupied *in the editor*.  Deliberately weaker
    /// than `CsGroup.isConfigured`, which means "a group the device will
    /// accept" and so demands at least one member: a slot being edited holds a
    /// kind and a name well before it holds members, and if visibility keyed
    /// off wire-validity the card would not appear when added and would vanish
    /// again the moment its last member was unchecked.
    private func groupSlotInUse(_ g: Int) -> Bool {
        let d = groupDrafts[g]
        return d.targetKind != CS_TARGET_NONE || !d.name.isEmpty || vm.csGroups[g].isConfigured
    }

    private var visibleGroups: [Int] {
        (0..<vm.csGroupCount).filter { groupSlotInUse($0) }
    }

    private var firstFreeGroup: Int? {
        (0..<vm.csGroupCount).first { !groupSlotInUse($0) }
    }

    /// Bindings currently pointed at a group, so removing one can say what it
    /// will break.  The firmware deactivates dependants rather than refusing
    /// the edit (spec §4.4), which is easy to do by accident without a warning.
    private func bindingsUsingGroup(_ g: Int) -> [Int] {
        (0..<slotCount).filter {
            let b = vm.csBindings[$0]
            return b.isConfigured && b.flags & CS_FLAG_GROUP != 0 && Int(b.target) == g
        }
    }

    /// Cards then the add row, the shape the Controls page uses: the button
    /// belongs after the list it appends to, and an empty list gets a centered
    /// empty state carrying the button instead.
    @ViewBuilder
    private var groupsSection: some View {
        if visibleGroups.isEmpty {
            Section {
                VStack(spacing: 14) {
                    Image(systemName: "rectangle.3.group")
                        .font(.system(size: 28))
                        .foregroundColor(.secondary)
                    VStack(spacing: 3) {
                        Text("No Channel Groups Configured")
                            .font(.headline)
                        Text("Name a set of channels so one control can drive them together - a stereo pair, a zone, every output at once.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 340)
                    }
                    addGroupButton(prominent: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            }
        } else {
            ForEach(cardIDs("group", visibleGroups)) { key in
                groupCard(key.index)
            }
            Section {
                HStack {
                    addGroupButton(prominent: false)
                    Spacer()
                    if firstFreeGroup == nil {
                        Text("All \(vm.csGroupCount) group slots are in use.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func addGroupButton(prominent: Bool) -> some View {
        let button = Button { addGroup() } label: {
            Label("Add Group", systemImage: "plus")
        }
        .fixedSize()
        .disabled(firstFreeGroup == nil || !vm.isDeviceConnected)

        if prominent {
            button.buttonStyle(.borderedProminent).controlSize(.regular)
        } else {
            // Explicitly bordered: "Add Control" is a Menu with
            // .menuStyle(.button), which is always drawn as a bordered button,
            // so a bare Button left on .automatic would not match it.
            button.buttonStyle(.bordered).controlSize(.regular)
        }
    }

    /// Create a group in the first free slot and open its card.  One animation
    /// transaction, like addControl: split in two, the row inserts instantly
    /// and then springs open, moving everything below it twice.  Unlike a new
    /// control this is not applied yet - a group with no members is not a group
    /// the device will store.
    private func addGroup() {
        guard let g = firstFreeGroup else { return }
        var fresh = CsGroup()
        fresh.targetKind = CS_TARGET_OUTPUT_CH
        fresh.name = "Group \(g + 1)"
        groupMessages[g] = nil
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            groupDrafts[g] = fresh
            expandedGroups.insert(g)
        }
    }

    @ViewBuilder
    private func groupCard(_ g: Int) -> some View {
        let draft = groupDrafts[g]
        let expanded = expandedGroups.contains(g)
        let dirty = draft != vm.csGroups[g]
        Section {
            HStack(spacing: 12) {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        if expanded { expandedGroups.remove(g) } else { expandedGroups.insert(g) }
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)

                Image(systemName: "rectangle.3.group")
                    .font(.system(size: 13))
                    .foregroundColor(.accentColor)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    LeftAlignedTextField(text: Binding(
                        get: { groupDrafts[g].name },
                        set: { groupDrafts[g].name = String($0.prefix(CS_NAME_LEN - 1)) }),
                                         placeholder: "Group \(g + 1)")
                        .frame(maxWidth: 240, alignment: .leading)
                    Text(groupSummary(draft))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if let s = vm.csExtStatus.groupStatus.indices.contains(g) ? vm.csExtStatus.groupStatus[g] : nil,
                   s != 0, vm.csGroups[g].isConfigured {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.caption)
                        .help(statusMessage(s).message)
                }
                Button(role: .destructive) { removeGroup(g) } label: {
                    Image(systemName: "trash").font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .disabled(applyingGroup == g || (vm.csGroups[g].isConfigured && !vm.isDeviceConnected))
            }
            .padding(.vertical, 4)

            if expanded {
                settingRow(title: "Channel Type",
                           detail: "Which set of channels the members are numbered in.",
                           icon: "square.stack.3d.up") {
                    Picker("", selection: Binding(
                        get: { groupDrafts[g].targetKind },
                        set: { newKind in
                            // The mask means different channels under a
                            // different kind, so it cannot carry over.
                            groupDrafts[g].targetKind = newKind
                            groupDrafts[g].memberMask = 0
                        })) {
                        Text("Inputs").tag(CS_TARGET_INPUT_CH)
                        Text("Outputs").tag(CS_TARGET_OUTPUT_CH)
                        Text("All Channels").tag(CS_TARGET_DSP_CH)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                groupMemberGrid(g)
                if !bindingsUsingGroup(g).isEmpty {
                    Text("Used by \(bindingsUsingGroup(g).count) control\(bindingsUsingGroup(g).count == 1 ? "" : "s"). Emptying this group or changing its channel type deactivates them until it fits again.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            if expanded || dirty || applyingGroup == g || groupMessages[g] != nil {
                HStack(spacing: 8) {
                    if let msg = groupMessages[g], msg.isError, !dirty {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange).font(.caption)
                        Text(msg.message).font(.caption).foregroundColor(.orange)
                    } else if dirty && !draft.isConfigured {
                        // The device only stores a group with members; an
                        // all-zero record means "clear the slot", which is what
                        // the trash button is for.
                        Text("Pick at least one channel.")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer(minLength: 8)
                    if applyingGroup == g { ProgressView().controlSize(.small) }
                    Button("Revert") { groupDrafts[g] = vm.csGroups[g]; groupMessages[g] = nil }
                        .buttonStyle(.plain)
                        .foregroundColor(dirty ? .accentColor : .secondary.opacity(0.5))
                        .disabled(!dirty || applyingGroup == g)
                    Button("Apply") { applyGroup(g) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!dirty || !draft.isConfigured || applyingGroup == g
                                  || csBusy || !vm.isDeviceConnected)
                }
            }
        }
    }

    /// The member checkboxes.  Channel numbering follows the group's kind, so
    /// the labels come from the same helper the binding's channel picker uses.
    @ViewBuilder
    private func groupMemberGrid(_ g: Int) -> some View {
        let kind = groupDrafts[g].targetKind
        let count = groupChannelCount(kind)
        VStack(alignment: .leading, spacing: 6) {
            settingLabel(title: "Members",
                         detail: "Every channel this group drives together.",
                         icon: "checklist")
            if count == 0 {
                Text("No channels of this type on the connected device.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else {
                // Fixed column count, not `.adaptive`: an adaptive grid picks
                // its columns from the width it is offered, which inside a Form
                // settles a frame after the card opens - so the card's height
                // changes once more mid-animation and the rows below it kick.
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3),
                          alignment: .leading, spacing: 6) {
                    ForEach(Array(0..<count), id: \.self) { ch in
                        Toggle(isOn: Binding(
                            get: { groupDrafts[g].memberMask & (UInt32(1) << UInt32(ch)) != 0 },
                            set: { on in
                                let bit = UInt32(1) << UInt32(ch)
                                if on { groupDrafts[g].memberMask |= bit }
                                else { groupDrafts[g].memberMask &= ~bit }
                            })) {
                            Text(groupChannelName(kind, ch)).font(.caption)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// How many channels a group kind addresses on this device.  Taken from a
    /// noun that targets that space so the counts stay device-served, the same
    /// rule the rest of the page follows.
    private func groupChannelCount(_ kind: UInt8) -> Int {
        for nd in vm.csNounDescs where nd.actions != 0 && nd.targetCount > 0 {
            if nd.targetKind == kind { return Int(nd.targetCount) }
            // DSP_BAND nouns are numbered in the DSP channel space too.
            if kind == CS_TARGET_DSP_CH && nd.targetKind == CS_TARGET_DSP_BAND { return Int(nd.targetCount) }
        }
        return 0
    }

    private func groupChannelName(_ kind: UInt8, _ ch: Int) -> String {
        targetName(CsNounDesc(targetKind: kind, targetCount: 255), ch)
    }

    /// "4 outputs - Out 1, Out 2, ..." for the collapsed card.
    private func groupSummary(_ group: CsGroup) -> String {
        guard group.isConfigured else { return "No channels selected." }
        let names = group.members.map { groupChannelName(group.targetKind, $0) }
        let head = names.prefix(4).joined(separator: ", ")
        return names.count > 4 ? "\(head) +\(names.count - 4) more" : head
    }

    private func removeGroup(_ g: Int) {
        groupMessages[g] = nil
        guard vm.csGroups[g].isConfigured else {
            // Never applied: dropping the draft is enough.
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                groupDrafts[g] = CsGroup()
                expandedGroups.remove(g)
            }
            return
        }
        // Collapse and clear in one transaction, then push the all-zero record
        // that clears the slot on the device.
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            groupDrafts[g] = CsGroup()
            expandedGroups.remove(g)
        }
        applyGroup(g)
    }

    private func applyGroup(_ g: Int) {
        let group = groupDrafts[g]
        applyingGroup = g
        groupMessages[g] = nil
        coordinator.beginCsOperation()
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setCsGroup(g, group: group)
            DispatchQueue.main.async {
                applyingGroup = nil
                coordinator.endCsOperation()
                groupDrafts[g] = vm.csGroups[g]
                let msg = statusMessage(status)
                groupMessages[g] = msg.isError ? msg : nil
            }
        }
    }

    // MARK: Macros (caps v9; groups+macros spec §1.4)
    //
    // A macro is a short sequence of parameter changes any button-shaped event
    // can fire through the MACRO noun.  Each step is a stripped binding - noun,
    // action, target, operands - plus a delay that elapses before it runs, so
    // the editor below reuses the same caps-driven pickers the IR command cards
    // use.  One macro runs at a time; firing another cancels it.

    private var visibleMacros: [Int] {
        (0..<vm.csMacroCount).filter { macroDrafts[$0].isConfigured || vm.csMacros[$0].isConfigured }
    }

    private var firstFreeMacro: Int? {
        (0..<vm.csMacroCount).first { !macroDrafts[$0].isConfigured && !vm.csMacros[$0].isConfigured }
    }

    @ViewBuilder
    private var macrosSection: some View {
        if visibleMacros.isEmpty {
            Section {
                VStack(spacing: 14) {
                    Image(systemName: "list.number")
                        .font(.system(size: 28))
                        .foregroundColor(.secondary)
                    VStack(spacing: 3) {
                        Text("No Macros Configured")
                            .font(.headline)
                        Text("Run a short sequence of changes from a single press: select an input and load a preset, switch monitors, mute after a delay.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 340)
                    }
                    addMacroButton(prominent: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            }
        } else {
            ForEach(cardIDs("macro", visibleMacros)) { key in
                macroCard(key.index)
            }
            Section {
                HStack {
                    addMacroButton(prominent: false)
                    Spacer()
                    if firstFreeMacro == nil {
                        Text("All \(vm.csMacroCount) macro slots are in use.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func addMacroButton(prominent: Bool) -> some View {
        let button = Button { addMacro() } label: {
            Label("Add Macro", systemImage: "plus")
        }
        .fixedSize()
        .disabled(firstFreeMacro == nil || !vm.isDeviceConnected)

        if prominent {
            button.buttonStyle(.borderedProminent).controlSize(.regular)
        } else {
            // Explicitly bordered: "Add Control" is a Menu with
            // .menuStyle(.button), which is always drawn as a bordered button,
            // so a bare Button left on .automatic would not match it.
            button.buttonStyle(.bordered).controlSize(.regular)
        }
    }

    /// Create a macro in the first free slot and open its card.  Not applied
    /// yet: an empty macro is a valid no-op on the device, but there is nothing
    /// worth storing until it has steps.
    private func addMacro() {
        guard let m = firstFreeMacro else { return }
        var fresh = CsMacro()
        fresh.name = "Macro \(m + 1)"
        macroMessages[m] = nil
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            macroDrafts[m] = fresh
            expandedMacros.insert(m)
        }
    }

    @ViewBuilder
    private func macroCard(_ m: Int) -> some View {
        let draft = macroDrafts[m]
        let expanded = expandedMacros.contains(m)
        let dirty = draft != vm.csMacros[m]
        let running = Int(vm.csExtStatus.macroRunning) == m
        Section {
            HStack(spacing: 12) {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        if expanded { expandedMacros.remove(m) } else { expandedMacros.insert(m) }
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)

                Image(systemName: running ? "play.circle.fill" : "list.number")
                    .font(.system(size: 13))
                    .foregroundColor(running ? .green : .accentColor)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    LeftAlignedTextField(text: Binding(
                        get: { macroDrafts[m].name },
                        set: { macroDrafts[m].name = String($0.prefix(CS_NAME_LEN - 1)) }),
                                         placeholder: "Macro \(m + 1)")
                        .frame(maxWidth: 240, alignment: .leading)
                    Text(macroSummary(draft, running: running))
                        .font(.caption)
                        .foregroundColor(running ? .green : .secondary)
                }
                Spacer()
                if let s = vm.csExtStatus.macroStatus.indices.contains(m) ? vm.csExtStatus.macroStatus[m] : nil,
                   s != 0, vm.csMacros[m].isConfigured {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.caption)
                        .help(statusMessage(s).message)
                }
                // Firing tests the sequence as stored on the device, so it is
                // offered only once the draft has been applied.
                Button { fireMacro(m) } label: {
                    Image(systemName: running ? "stop.fill" : "play.fill").font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .help(running ? "Stop this macro" : "Run this macro now")
                .disabled(!vm.isDeviceConnected || (!running && vm.csMacros[m].stepCount == 0))

                Button(role: .destructive) { removeMacro(m) } label: {
                    Image(systemName: "trash").font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .disabled(applyingMacro == m || (vm.csMacros[m].isConfigured && !vm.isDeviceConnected))
            }
            .padding(.vertical, 4)

            if expanded {
                ForEach(Array(0..<Int(macroDrafts[m].stepCount)), id: \.self) { s in
                    macroStepRows(m, s)
                }
                HStack {
                    Button {
                        let n = Int(macroDrafts[m].stepCount)
                        guard n < vm.csMacroStepCount else { return }
                        macroDrafts[m].steps[n] = defaultMacroStep()
                        macroDrafts[m].stepCount = UInt8(n + 1)
                    } label: {
                        Label("Add Step", systemImage: "plus")
                    }
                    .disabled(Int(macroDrafts[m].stepCount) >= vm.csMacroStepCount)
                    Spacer()
                    if Int(macroDrafts[m].stepCount) >= vm.csMacroStepCount {
                        Text("A macro holds up to \(vm.csMacroStepCount) steps.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }

            if expanded || dirty || applyingMacro == m || macroMessages[m] != nil {
                HStack(spacing: 8) {
                    if let msg = macroMessages[m], msg.isError, !dirty {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange).font(.caption)
                        Text(msg.message).font(.caption).foregroundColor(.orange)
                    }
                    Spacer(minLength: 8)
                    if applyingMacro == m { ProgressView().controlSize(.small) }
                    Button("Revert") { macroDrafts[m] = vm.csMacros[m]; macroMessages[m] = nil }
                        .buttonStyle(.plain)
                        .foregroundColor(dirty ? .accentColor : .secondary.opacity(0.5))
                        .disabled(!dirty || applyingMacro == m)
                    Button("Apply") { applyMacro(m) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!dirty || applyingMacro == m || csBusy || !vm.isDeviceConnected)
                }
            }
        }
    }

    /// One step's editor: the header row (number, summary, reorder, delete) and
    /// the same noun / action / target / operand pickers a binding gets, minus
    /// everything that only means something on a physical control.
    @ViewBuilder
    private func macroStepRows(_ m: Int, _ s: Int) -> some View {
        let step = macroDrafts[m].steps[s]
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("\(s + 1)")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(width: 16, alignment: .trailing)
                Text(macroStepSummary(step))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button { moveMacroStep(m, s, by: -1) } label: {
                    Image(systemName: "arrow.up").font(.system(size: 10))
                }
                .buttonStyle(.borderless).foregroundColor(.secondary)
                .disabled(s == 0)
                Button { moveMacroStep(m, s, by: 1) } label: {
                    Image(systemName: "arrow.down").font(.system(size: 10))
                }
                .buttonStyle(.borderless).foregroundColor(.secondary)
                .disabled(s >= Int(macroDrafts[m].stepCount) - 1)
                Button(role: .destructive) { removeMacroStep(m, s) } label: {
                    Image(systemName: "minus.circle").font(.system(size: 11))
                }
                .buttonStyle(.borderless).foregroundColor(.secondary)
            }

            macroStepNounRow(m, s)
            macroStepActionRow(m, s)
            macroStepTargetRows(m, s)
            macroStepOperandRows(m, s)
            settingRow(title: "Wait Before",
                       detail: "Delay after the previous step before this one runs.",
                       icon: "clock") {
                ValueField(label: "s", value: csDecodeStepDelay(macroDrafts[m].steps[s].preDelay),
                           width: 64, scrollStep: 0.1, minValue: 0, maxDecimals: 2) { v in
                    macroDrafts[m].steps[s].preDelay = csEncodeStepDelay(v)
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// Nouns a macro step can drive: those accepting at least one step action.
    private func macroStepNouns() -> [Int] {
        let mask = CS_MACRO_STEP_ACTIONS.reduce(UInt16(0)) { $0 | CS_ACT_BIT($1) }
        return (0..<vm.csNounDescs.count).filter { n in
            n != CS_NOUN_MACRO && n != CS_NOUN_PAGE_VALUE
                && (vm.csNounDescs[n].actions & mask) != 0
        }
    }

    private func macroStepActions(_ noun: Int) -> [Int] {
        guard let nd = nounDesc(noun) else { return [] }
        return CS_MACRO_STEP_ACTIONS.filter { (nd.actions & CS_ACT_BIT($0)) != 0 }
    }

    @ViewBuilder
    private func macroStepNounRow(_ m: Int, _ s: Int) -> some View {
        let nouns = macroStepNouns()
        settingRow(title: "Change", detail: "Which function this step changes.", icon: "slider.horizontal.3") {
            Picker("", selection: Binding(
                get: { Int(macroDrafts[m].steps[s].noun) },
                set: { newNoun in
                    var st = macroDrafts[m].steps[s]
                    guard newNoun != Int(st.noun) else { return }
                    st.noun = UInt8(newNoun)
                    st.target = 0; st.index = 0
                    let acts = macroStepActions(newNoun)
                    if !acts.contains(Int(st.action)) { st.action = UInt8(acts.first ?? CS_ACT_SET) }
                    macroDrafts[m].steps[s] = defaultMacroStepOperands(st)
                })) {
                ForEach(nouns, id: \.self) { n in
                    Text(nounName(n, forType: CS_TYPE_BUTTON)).tag(n)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    @ViewBuilder
    private func macroStepActionRow(_ m: Int, _ s: Int) -> some View {
        let noun = Int(macroDrafts[m].steps[s].noun)
        let acts = macroStepActions(noun)
        if acts.count > 1 {
            settingRow(title: "How", detail: "What this step does to it.", icon: "hand.tap") {
                Picker("", selection: Binding(
                    get: { Int(macroDrafts[m].steps[s].action) },
                    set: { newAction in
                        var st = macroDrafts[m].steps[s]
                        guard newAction != Int(st.action) else { return }
                        st.action = UInt8(newAction)
                        macroDrafts[m].steps[s] = defaultMacroStepOperands(st)
                    })) {
                    ForEach(acts, id: \.self) { a in
                        Text(actionName(a, noun: noun)).tag(a)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func macroStepTargetRows(_ m: Int, _ s: Int) -> some View {
        let step = macroDrafts[m].steps[s]
        let noun = Int(step.noun)
        if let nd = nounDesc(noun), nd.isTargeted {
            let grouped = step.isGrouped
            // Same merged picker as a binding's target (see targetRows).
            let usable = Int(step.action) == CS_ACT_TRIGGER ? [] : compatibleGroups(forNoun: noun)
            settingRow(title: usable.isEmpty && !grouped ? targetNoun(nd) : "Channel or Group",
                       detail: usable.isEmpty && !grouped
                           ? "Which \(targetNoun(nd).lowercased()) this step affects."
                           : "Which channel, or named set of channels, this step affects.",
                       icon: grouped ? "rectangle.3.group" : "square.stack.3d.up") {
                Picker("", selection: Binding<CsTargetChoice>(
                    get: {
                        let st = macroDrafts[m].steps[s]
                        return st.isGrouped ? .group(Int(st.target)) : .channel(Int(st.target))
                    },
                    set: { choice in
                        var st = macroDrafts[m].steps[s]
                        switch choice {
                        case .channel(let c): st.flags &= ~CS_FLAG_GROUP; st.target = UInt8(c)
                        case .group(let g):   st.flags |= CS_FLAG_GROUP;  st.target = UInt8(g)
                        }
                        if nounDesc(Int(st.noun))?.hasBand == true {
                            let opts = bandOptions(noun: Int(st.noun), target: Int(st.target),
                                                   grouped: st.isGrouped)
                            if !opts.contains(Int(st.index)) { st.index = UInt8(opts.first ?? 0) }
                        }
                        macroDrafts[m].steps[s] = st
                    })) {
                    Section(targetNounPlural(nd)) {
                        ForEach(targetChoices(nd, noun: noun), id: \.self) { t in
                            Text(targetName(nd, t)).tag(CsTargetChoice.channel(t))
                        }
                    }
                    if !usable.isEmpty {
                        Section("Groups") {
                            ForEach(usable, id: \.self) { g in
                                Text(groupMenuLabel(g)).tag(CsTargetChoice.group(g))
                            }
                        }
                    }
                    if grouped, !usable.contains(Int(step.target)) {
                        Text(groupMenuLabel(Int(step.target))).tag(CsTargetChoice.group(Int(step.target)))
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if nd.hasBand {
                let bands = bandOptions(noun: noun, target: Int(step.target), grouped: grouped)
                settingRow(title: "Band", detail: "Which filter band this step affects.",
                           icon: "waveform.path.ecg") {
                    Picker("", selection: Binding(
                        get: { Int(macroDrafts[m].steps[s].index) },
                        set: { macroDrafts[m].steps[s].index = UInt8($0) })) {
                        ForEach(bands, id: \.self) { b in Text(bandName(b)).tag(b) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
        }
    }

    @ViewBuilder
    private func macroStepOperandRows(_ m: Int, _ s: Int) -> some View {
        let step = macroDrafts[m].steps[s]
        let noun = Int(step.noun)
        let nd = nounDesc(noun)
        let kind = nd?.kind ?? CS_KIND_BOOL
        let unit = nd?.unit ?? CS_UNIT_DB
        switch Int(step.action) {
        case CS_ACT_SET:
            if kind == CS_KIND_CONTINUOUS {
                let lo = csDecodeValue(nd?.minQ8 ?? 0, unit: unit)
                let hi = csDecodeValue(nd?.maxQ8 ?? 0, unit: unit)
                settingRow(title: "Set To",
                           detail: "The value this step applies (\(fmtUnit(lo, unit)) to \(fmtUnit(hi, unit))).",
                           icon: "target") {
                    ValueField(label: csUnitSymbol(unit),
                               value: csDecodeValue(macroDrafts[m].steps[s].value, unit: unit),
                               width: 64, scrollStep: unitScrollStep(unit),
                               maxDecimals: unitDecimals(unit)) { v in
                        macroDrafts[m].steps[s].value = csEncodeValue(min(hi, max(lo, v)), unit: unit)
                    }
                }
            } else if kind == CS_KIND_BOOL {
                settingRow(title: "Set To", detail: "The state this step applies.", icon: "switch.2") {
                    Picker("", selection: Binding(
                        get: { macroDrafts[m].steps[s].value != 0 },
                        set: { macroDrafts[m].steps[s].value = $0 ? 1 : 0 })) {
                        Text(boolLabel(noun, on: true)).tag(true)
                        Text(boolLabel(noun, on: false)).tag(false)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            } else {
                settingRow(title: "Set To", detail: "The selection this step applies.", icon: "list.number") {
                    Picker("", selection: Binding(
                        get: { Int(macroDrafts[m].steps[s].value) },
                        set: { macroDrafts[m].steps[s].value = Int16($0) })) {
                        ForEach(Array(0..<max(1, Int(nd?.enumCount ?? 1))), id: \.self) { i in
                            Text(enumValueLabel(noun: noun, value: i)).tag(i)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
        case CS_ACT_INC, CS_ACT_DEC:
            if kind == CS_KIND_CONTINUOUS {
                let isLog = csUnitIsLog(unit)
                let cur = macroDrafts[m].steps[s].step == 0
                    ? csDefaultStep(unit)
                    : csDecodeStep(macroDrafts[m].steps[s].step, unit: unit)
                settingRow(title: "Step Size",
                           detail: isLog ? "How far each run moves it, in octaves."
                                         : "How far each run moves it.",
                           icon: "arrow.up.arrow.down") {
                    ValueField(label: isLog ? "oct" : csUnitSymbol(unit), value: cur, width: 64,
                               scrollStep: isLog ? csDefaultStep(unit) : unitScrollStep(unit),
                               minValue: 0,
                               maxDecimals: isLog ? 3 : unitDecimals(unit)) { v in
                        macroDrafts[m].steps[s].step = csEncodeStep(v, unit: unit)
                    }
                }
            } else if kind == CS_KIND_ENUM {
                flagStepToggleForMacro(m, s)
            }
        default:
            EmptyView()   // TOGGLE and TRIGGER carry no operand
        }
    }

    /// Enum steps can wrap past the ends, the one flag a macro step shares with
    /// a button binding.
    @ViewBuilder
    private func flagStepToggleForMacro(_ m: Int, _ s: Int) -> some View {
        Toggle(isOn: Binding(
            get: { macroDrafts[m].steps[s].flags & CS_FLAG_WRAP != 0 },
            set: { on in
                if on { macroDrafts[m].steps[s].flags |= CS_FLAG_WRAP }
                else { macroDrafts[m].steps[s].flags &= ~CS_FLAG_WRAP }
            })) {
            settingLabel(title: "Wrap Around",
                         detail: "Step past the last position back to the first.",
                         icon: "arrow.triangle.2.circlepath")
        }
        .toggleStyle(.switch)
    }

    /// A fresh step: the first noun that accepts a step action, with sensible
    /// operands, so a newly added step is already valid.
    private func defaultMacroStep() -> CsMacroStep {
        var st = CsMacroStep()
        let noun = macroStepNouns().first ?? CS_NOUN_USER_MUTE
        st.noun = UInt8(noun)
        st.action = UInt8(macroStepActions(noun).first ?? CS_ACT_SET)
        return defaultMacroStepOperands(st)
    }

    /// Reset a step's operands for its action and noun kind, mirroring
    /// `defaultOperands` for bindings.
    private func defaultMacroStepOperands(_ step: CsMacroStep) -> CsMacroStep {
        var st = step
        let nd = nounDesc(Int(st.noun))
        let kind = nd?.kind ?? CS_KIND_BOOL
        st.value = 0
        st.step = 0
        // Only WRAP and GROUP are legal on a step; drop WRAP where it means
        // nothing so a leftover bit can't fail validation.
        let isEnumStep = kind == CS_KIND_ENUM
            && (Int(st.action) == CS_ACT_INC || Int(st.action) == CS_ACT_DEC)
        if !isEnumStep { st.flags &= ~CS_FLAG_WRAP }
        switch Int(st.action) {
        case CS_ACT_SET:
            if kind == CS_KIND_CONTINUOUS { st.value = nd?.maxQ8 ?? 0 }
            else if kind == CS_KIND_BOOL { st.value = 1 }
        default:
            break
        }
        // A trigger is never grouped, the same rule bindings follow.
        if Int(st.action) == CS_ACT_TRIGGER || nd?.isTargeted != true {
            st.flags &= ~CS_FLAG_GROUP
            st.target = 0
        }
        return st
    }

    private func moveMacroStep(_ m: Int, _ s: Int, by delta: Int) {
        let dest = s + delta
        guard dest >= 0, dest < Int(macroDrafts[m].stepCount) else { return }
        macroDrafts[m].steps.swapAt(s, dest)
    }

    /// Remove a step and close the gap: the sequencer runs `steps[0..<count]`,
    /// so a hole in the middle would execute as a skipped empty record rather
    /// than shortening the macro.
    private func removeMacroStep(_ m: Int, _ s: Int) {
        var steps = macroDrafts[m].steps
        let count = Int(macroDrafts[m].stepCount)
        guard s < count else { return }
        steps.remove(at: s)
        steps.append(CsMacroStep())
        macroDrafts[m].steps = steps
        macroDrafts[m].stepCount = UInt8(count - 1)
    }

    private func removeMacro(_ m: Int) {
        macroMessages[m] = nil
        guard vm.csMacros[m].isConfigured else {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                macroDrafts[m] = CsMacro()
                expandedMacros.remove(m)
            }
            return
        }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            macroDrafts[m] = CsMacro()
            expandedMacros.remove(m)
        }
        applyMacro(m)
    }

    private func applyMacro(_ m: Int) {
        let macro = macroDrafts[m]
        applyingMacro = m
        macroMessages[m] = nil
        coordinator.beginCsOperation()
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setCsMacro(m, macro: macro)
            DispatchQueue.main.async {
                applyingMacro = nil
                coordinator.endCsOperation()
                macroDrafts[m] = vm.csMacros[m]
                let msg = statusMessage(status)
                macroMessages[m] = msg.isError ? msg : nil
            }
        }
    }

    private func fireMacro(_ m: Int) {
        let running = Int(vm.csExtStatus.macroRunning) == m
        DispatchQueue.global(qos: .userInitiated).async {
            _ = vm.csMacroFire(running ? CS_MACRO_FIRE_CANCEL : UInt16(m))
            // Nothing pushes sequencer progress to the host, so the running
            // badge would otherwise stick at whatever the single post-fire read
            // saw.  Follow the run until it ends, with a ceiling: a macro whose
            // steps carry minute-scale delays can outlast any sane poll, and a
            // stale badge is better than a poll that never stops.
            for _ in 0..<120 {
                Thread.sleep(forTimeInterval: 0.25)
                // Test the returned packet, not the @Published copy: that one
                // is updated on the main thread and would not be visible here.
                guard let st = vm.fetchCsExtStatus(), st.isRunning else { break }
            }
        }
    }

    /// "3 steps - 1.5 s total" for the collapsed card.
    private func macroSummary(_ macro: CsMacro, running: Bool) -> String {
        if running {
            let step = Int(vm.csExtStatus.macroStep) + 1
            return "Running - step \(step) of \(macro.stepCount)."
        }
        let n = Int(macro.stepCount)
        guard n > 0 else { return "No steps yet." }
        let total = macro.activeSteps.reduce(Float(0)) { $0 + csDecodeStepDelay($1.preDelay) }
        let base = "\(n) step\(n == 1 ? "" : "s")"
        return total > 0 ? "\(base), \(fmtDelaySeconds(total)) total" : base
    }

    /// One step in words, for the row header.
    private func macroStepSummary(_ step: CsMacroStep) -> String {
        let noun = nounName(Int(step.noun), forType: CS_TYPE_BUTTON)
        let target: String
        if let nd = nounDesc(Int(step.noun)), nd.isTargeted {
            target = step.isGrouped
                ? " (\(vm.csGroupName(Int(step.target))))"
                : " (\(targetName(nd, Int(step.target))))"
        } else {
            target = ""
        }
        let wait = step.preDelay == 0 ? "" : "After \(fmtDelaySeconds(csDecodeStepDelay(step.preDelay))), "
        let verb: String
        switch Int(step.action) {
        case CS_ACT_SET:     verb = "set \(noun)\(target)"
        case CS_ACT_TOGGLE:  verb = "toggle \(noun)\(target)"
        case CS_ACT_INC:     verb = "raise \(noun)\(target)"
        case CS_ACT_DEC:     verb = "lower \(noun)\(target)"
        case CS_ACT_TRIGGER: verb = noun.lowercased()
        default:             verb = noun
        }
        return wait.isEmpty ? verb.prefix(1).uppercased() + verb.dropFirst() : wait + verb
    }

    /// Seconds in the most readable unit, shared by the macro summaries.
    private func fmtDelaySeconds(_ s: Float) -> String {
        if s < 60 { return String(format: s < 10 ? "%.2g s" : "%.0f s", s) }
        let mins = s / 60
        return String(format: mins == mins.rounded() ? "%.0f min" : "%.1f min", mins)
    }

    // MARK: Apply / Save / Revert (preview model; spec §3.5)

    /// True while any deferred Control Surfaces operation is in flight - they
    /// share one status channel (spec §3.2), so each disables the others.  The
    /// gate lives on the coordinator because Save/Revert moved to the shared
    /// bar: this page claims it around its applies and learns, the coordinator
    /// around the bar's save/revert.
    private var csBusy: Bool { coordinator.csBusy }

    /// The "Add Control" menu: picking a component type directly creates its
    /// card, already seeded with sensible defaults.
    @ViewBuilder
    private func addMenu(prominent: Bool) -> some View {
        let menu = Menu {
            ForEach(addableTypes, id: \.self) { t in
                Button { addControl(type: t) } label: {
                    Label(typeName(t), systemImage: typeIcon(t))
                }
            }
        } label: {
            Label("Add Control", systemImage: "plus")
        }
        .menuStyle(.button)
        .fixedSize()
        .disabled(firstFreeSlot == nil || !vm.isDeviceConnected || bindingWiredOnly)
        .help(bindingWiredOnly ? DeviceLinkStatus.wiredOnlyHelp : "")

        if prominent {
            menu.buttonStyle(.borderedProminent).controlSize(.regular)
        } else {
            menu.controlSize(.regular)
        }
    }

    /// Create a new binding of `type` in the first free slot so its editor card
    /// appears, and apply it to the device right away as a live preview.  A new
    /// control seeded with sensible defaults is already valid, so it should work
    /// the moment it's added; only later edits are staged and pushed with Apply.
    private func addControl(type: Int) {
        guard let slot = firstFreeSlot else { return }
        // Seeded from the device's answer for this slot when it has arrived;
        // otherwise the pin is a guess, so leave it for the user to check and apply.
        let answered = csAvail(slot, type) != nil
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            drafts[slot] = makeBinding(type: type, slot: slot)
            expandedSlots.insert(slot)   // open the new card for editing
        }
        slotMessages[slot] = nil
        if answered {
            applySlot(slot)
        } else {
            slotMessages[slot] = ("Check the pin, then Apply", false)
        }
    }

    /// Remove a control.  If it was applied to the device, clear the slot there
    /// too (send CS_TYPE_NONE); an unapplied new draft is just dropped locally.
    private func removeControl(_ slot: Int) {
        slotMessages[slot] = nil
        nameEdits[slot] = nil
        expandedSlots.remove(slot)
        let hadName = slot < vm.csNames.count && !vm.csNames[slot].isEmpty
        // Bind the removal to the device it was issued for; a switch between
        // the individual clears must not redirect them to the new device.
        let generation = vm.transport.generation
        guard vm.csBindings[slot].isConfigured else {
            // Never applied to the device - just drop the local draft.  A name
            // set for the slot is device state, so clear it there too.
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                drafts[slot] = CsBinding()
            }
            if hadName && vm.isDeviceConnected {
                DispatchQueue.global(qos: .userInitiated).async {
                    guard vm.transport.generation == generation else { return }
                    _ = vm.setCsName(slot: slot, name: "")
                }
            }
            return
        }
        applyingSlot = slot
        coordinator.beginCsOperation()
        DispatchQueue.global(qos: .userInitiated).async {
            func bail() {
                DispatchQueue.main.async { applyingSlot = nil; coordinator.endCsOperation() }
            }
            guard vm.transport.generation == generation else { return bail() }
            _ = vm.setCsBinding(slot: slot, binding: CsBinding())
            guard vm.transport.generation == generation else { return bail() }
            if hadName { _ = vm.setCsName(slot: slot, name: "") }
            DispatchQueue.main.async {
                applyingSlot = nil
                // Ahead of the guard: an abandoned remove must still release.
                coordinator.endCsOperation()
                guard vm.transport.generation == generation else { return }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    drafts[slot] = vm.csBindings[slot]   // now cleared on the device
                }
                slotMessages[slot] = nil
            }
        }
    }

    // MARK: Slot section

    @ViewBuilder
    private func slotSection(_ slot: Int) -> some View {
        let b = drafts[slot]
        let expanded = expandedSlots.contains(slot)
        Section {
            cardHeader(slot)

            if b.isConfigured && expanded {
                if vm.csBindings[slot].isConfigured && !vm.csStatus.isSlotActive(slot) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.caption)
                        Text(inactiveReason(slot))
                            .font(.caption2)
                            .foregroundColor(.orange)
                    }
                }

                if Int(b.type) == CS_TYPE_IR {
                    // The IR receiver is a container: pin + sense, then its
                    // learned remote-button command table (spec §2.7 / §6.8).
                    pinRows(slot)
                    flagToggle(slot, CS_FLAG_INVERT,
                               title: invertTitle(CS_TYPE_IR),
                               detail: invertDetail(CS_TYPE_IR),
                               icon: "bolt")
                    irCommandsSection(slot)
                } else if Int(b.type) == CS_TYPE_DISPLAY {
                    // Also a container: the panel's wiring and identity here,
                    // then what it shows (config + pages) below.
                    displayRejectionRow()
                    displayWiringRows(slot)
                    displayConfigRows()
                    displayPagesSection()
                } else if isAuxType(Int(b.type)) {
                    // An aux output owns its pin: live values first, then the
                    // wiring, timing and power-on behaviour (aux spec §2.1).
                    auxLiveRows(slot)
                    pinRows(slot)
                    flagToggle(slot, CS_FLAG_INVERT,
                               title: invertTitle(Int(b.type)),
                               detail: invertDetail(Int(b.type)),
                               icon: "bolt")
                    if Int(b.type) == CS_TYPE_AUX_PWM { auxPwmRows(slot) }
                    csDelayRows(slot)
                    auxBootRows(slot)
                    auxDriverRows(slot)
                } else {
                    nounRow(slot)
                    targetRows(slot)
                    if validActions(type: Int(b.type), noun: Int(b.noun)).count > 1 {
                        actionRow(slot)
                    }
                    if Int(b.type) == CS_TYPE_BUTTON {
                        eventRow(slot)
                    }
                    pinRows(slot)
                    operandRows(slot)
                    flagRows(slot)
                }
            }

            // A collapsed card still surfaces pending edits and apply results so
            // nothing actionable hides behind the fold.  Uses the broad
            // slotDirty so a staged remote-button edit keeps the receiver's one
            // Apply/Revert reachable even while the receiver is collapsed.
            if expanded || slotDirty(slot)
                || applyingSlot == slot || slotMessages[slot] != nil {
                applyRow(slot)
            }
        }
    }

    /// The card's identity row: a disclosure chevron, a tinted component badge
    /// (tap to swap the component type), an editable name over the
    /// plain-language summary, a live status pill, and the remove button.
    /// This row is all a collapsed card shows, so it carries everything needed
    /// to tell controls apart at a glance.
    @ViewBuilder
    private func cardHeader(_ slot: Int) -> some View {
        let b = drafts[slot]
        let type = Int(b.type)
        let expanded = expandedSlots.contains(slot)
        let hasName = !slotName(slot).isEmpty
        HStack(spacing: 12) {
            Button { toggleExpanded(slot) } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(expanded ? "Collapse" : "Expand")

            Menu {
                ForEach(typeMenuTypes(forSlot: slot), id: \.self) { t in
                    Button { typeBinding(slot).wrappedValue = t } label: {
                        Label(typeName(t), systemImage: typeIcon(t))
                    }
                    .disabled((t == CS_TYPE_IR && !irTypeAvailable(forSlot: slot))
                              || (t == CS_TYPE_DISPLAY && csAvail(slot, CS_TYPE_DISPLAY)?.status == CS_STATUS_DISPLAY_IN_USE))
                }
            } label: {
                csTypeBadge(type, size: 32)
            }
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Change the component type")

            VStack(alignment: .leading, spacing: 2) {
                LeftAlignedTextField(text: nameBinding(slot),
                                     placeholder: typeName(type))
                    .frame(maxWidth: 280, alignment: .leading)
                    .help("Click to rename this control")

                // When a custom name hides the component type, restate it in
                // the summary line.
                Text(hasName ? "\(typeName(type)) - \(verbPhrase(b))" : verbPhrase(b))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            statusPill(slot)
            Button(role: .destructive) {
                removeControl(slot)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .foregroundColor(.secondary)
            .help(bindingWiredOnly && vm.csBindings[slot].isConfigured ? DeviceLinkStatus.wiredOnlyHelp : "Remove this control")
            // Removing a device-stored binding needs the device; an unapplied
            // draft can be dropped any time.
            .disabled(applyingSlot == slot
                      || (vm.csBindings[slot].isConfigured && (!vm.isDeviceConnected || bindingWiredOnly)))
        }
        .padding(.vertical, 4)
    }

    /// A rounded, tinted gradient badge for a component type - the card's glyph.
    private func csTypeBadge(_ type: Int, size: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(typeTint(type).gradient)
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: typeIcon(type))
                    .font(.system(size: size * 0.48, weight: .medium))
                    .foregroundStyle(.white)
            )
            .shadow(color: typeTint(type).opacity(0.35), radius: 2, y: 1)
    }

    /// Dot-and-text status capsule reflecting the card's state: Pending (orange)
    /// when it holds edits not yet applied to the device (a binding edit or a
    /// staged rename), otherwise the live device state - Active (green) or
    /// Inactive (orange).  This pill is the single status indicator; the apply
    /// row no longer echoes "Applied".  A control auto-applies on add (draft ==
    /// live) so it reads Active, not stuck Pending; an applied-but-unsaved change
    /// surfaces on the global "unsaved changes" bar, not here.
    @ViewBuilder
    private func statusPill(_ slot: Int) -> some View {
        let (text, color): (String, Color) = {
            if slotDirty(slot) { return ("Pending", .orange) }
            if vm.csStatus.isSlotActive(slot) { return ("Active", .green) }
            return ("Inactive", .orange)
        }()
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption2.weight(.medium))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.12)))
    }

    // MARK: Noun / Action rows

    @ViewBuilder
    private func nounRow(_ slot: Int) -> some View {
        let type = Int(drafts[slot].type)
        let current = Int(drafts[slot].noun)
        let groups = nounGroups(forType: type)
        settingRow(title: "Controls",
                   detail: "The device function this control drives.",
                   icon: "slider.horizontal.3") {
            Menu {
                if groups.count <= 1 {
                    // A single category: list its functions directly, no submenu.
                    ForEach(groups.first?.nouns ?? [], id: \.self) { n in
                        nounMenuItem(slot, n, type: type, current: current, in: nil)
                    }
                } else {
                    ForEach(groups, id: \.cat.name) { group in
                        Menu(group.cat.name) {
                            ForEach(group.nouns, id: \.self) { n in
                                nounMenuItem(slot, n, type: type, current: current, in: group.cat)
                            }
                        }
                    }
                }
            } label: {
                Text(nounName(current, forType: type))
            }
            .menuStyle(.button)
            .fixedSize()
        }
    }

    /// One selectable function inside the Controls menu, check-marked when it's
    /// the slot's current noun.
    private func nounMenuItem(_ slot: Int, _ noun: Int, type: Int, current: Int,
                              in cat: NounCategory?) -> some View {
        let label = nounMenuLabel(noun, forType: type, in: cat)
        return Button { nounBinding(slot).wrappedValue = noun } label: {
            if noun == current {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }

    @ViewBuilder
    private func actionRow(_ slot: Int) -> some View {
        let type = Int(drafts[slot].type)
        let noun = Int(drafts[slot].noun)
        let (title, detail): (String, String) = {
            if isIndicatorType(type) { return ("Indicates", "How the LED reflects the function.") }
            if type == CS_TYPE_BUTTON { return ("On Press", "What a press does.") }
            return ("Behavior", "How this control drives the function.")
        }()
        settingRow(title: title, detail: detail, icon: "hand.tap") {
            Picker("", selection: actionBinding(slot)) {
                ForEach(validActions(type: type, noun: noun), id: \.self) { a in
                    Text(actionName(a, noun: noun)).tag(a)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    // MARK: Button gesture (event)

    /// Which press gesture a button binding responds to (spec §6.1).  Several
    /// button bindings can share one GPIO, one per gesture, to give a single
    /// button multiple functions.
    @ViewBuilder
    private func eventRow(_ slot: Int) -> some View {
        settingRow(title: "Gesture",
                   detail: "Which press gesture triggers this. Bind several to one button GPIO for multiple functions.",
                   icon: "hand.tap.fill") {
            Picker("", selection: Binding(
                get: { drafts[slot].event },
                set: { var nb = drafts[slot]; nb.event = $0; drafts[slot] = nb })) {
                Text("Press").tag(CS_EVENT_PRESS)
                Text("Long press").tag(CS_EVENT_LONG)
                Text("Double press").tag(CS_EVENT_DOUBLE)
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    // MARK: Target (channel / band) rows

    /// Channel (and, for filter nouns, band) address for a targeted noun
    /// (spec §4.4).  Hidden for untargeted nouns.
    @ViewBuilder
    private func targetRows(_ slot: Int) -> some View {
        if let nd = nounDesc(Int(drafts[slot].noun)), nd.isTargeted {
            let grouped = drafts[slot].flags & CS_FLAG_GROUP != 0
            // Channels and groups are one question - what does this control
            // affect - so they are one picker.  `target` meaning a channel or a
            // group index depending on CS_FLAG_GROUP is a wire detail; the
            // selection type carries it instead of a switch the user has to
            // find first.  TRIGGER is never groupable (the firmware has no
            // targeted trigger noun), so it simply contributes no group rows.
            let usable = Int(drafts[slot].action) == CS_ACT_TRIGGER
                ? [] : compatibleGroups(forNoun: Int(drafts[slot].noun))
            settingRow(title: usable.isEmpty && !grouped ? targetNoun(nd) : "Channel or Group",
                       detail: usable.isEmpty && !grouped
                           ? "Which \(targetNoun(nd).lowercased()) this control affects."
                           : "Which channel, or named set of channels, this control affects.",
                       icon: grouped ? "rectangle.3.group" : "square.stack.3d.up") {
                Picker("", selection: targetChoiceBinding(slot)) {
                    Section(targetNounPlural(nd)) {
                        ForEach(targetChoices(nd, noun: Int(drafts[slot].noun)), id: \.self) { t in
                            Text(targetName(nd, t)).tag(CsTargetChoice.channel(t))
                        }
                    }
                    if !usable.isEmpty {
                        Section("Groups") {
                            ForEach(usable, id: \.self) { g in
                                Text(groupMenuLabel(g)).tag(CsTargetChoice.group(g))
                            }
                        }
                    }
                    // A group that has since been emptied or re-kinded still
                    // has to show, or the picker would silently retarget the
                    // binding to a channel behind the user's back.
                    if grouped, !usable.contains(Int(drafts[slot].target)) {
                        Text(groupMenuLabel(Int(drafts[slot].target)))
                            .tag(CsTargetChoice.group(Int(drafts[slot].target)))
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if nd.hasBand {
                let bands = bandOptions(noun: Int(drafts[slot].noun),
                                        target: Int(drafts[slot].target), grouped: grouped)
                settingRow(title: "Band",
                           detail: grouped
                               ? "Which filter band this control affects, on every member of the group."
                               : "Which filter band this control affects.",
                           icon: "waveform.path.ecg") {
                    Picker("", selection: indexBinding(slot)) {
                        ForEach(bands, id: \.self) { band in
                            Text(bandName(band)).tag(band)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
        }
    }

    /// Valid filter bands for a DSP_BAND noun on a given DSP channel: PEQ bands
    /// 0-9 always, plus crossover bands 20-23 for FILTER_FREQ / FILTER_BYPASS on
    /// output channels (spec §4.4).
    private func bandOptions(noun: Int, dspChannel: Int) -> [Int] {
        var bands = Array(0..<10)
        let isOutput = dspChannel >= vm.chOut1
        if isOutput && (noun == CS_NOUN_FILTER_FREQ || noun == CS_NOUN_FILTER_BYPASS) {
            bands += [20, 21, 22, 23]
        }
        return bands
    }

    /// Bands offerable for a target that may be a group.  The firmware requires
    /// the band to be valid for *every* member, so a mixed input/output group
    /// offers only the bands they share (groups+macros spec §6) - picking a
    /// crossover band on such a group would just fail validation.
    private func bandOptions(noun: Int, target: Int, grouped: Bool) -> [Int] {
        guard grouped else { return bandOptions(noun: noun, dspChannel: target) }
        let members = (vm.csGroups.indices.contains(target) ? vm.csGroups[target] : CsGroup()).members
        guard !members.isEmpty else { return Array(0..<10) }
        var common: Set<Int>? = nil
        for m in members {
            let s = Set(bandOptions(noun: noun, dspChannel: m))
            common = common.map { $0.intersection(s) } ?? s
        }
        return (common ?? []).sorted()
    }

    private func targetBinding(_ slot: Int) -> Binding<Int> {
        Binding(
            get: { Int(drafts[slot].target) },
            set: { newTarget in
                var b = drafts[slot]
                b.target = UInt8(newTarget)
                // Re-clamp the band if the new channel (or group) doesn't offer
                // the current one.
                if nounDesc(Int(b.noun))?.hasBand == true {
                    let opts = bandOptions(noun: Int(b.noun), target: newTarget,
                                           grouped: b.flags & CS_FLAG_GROUP != 0)
                    if !opts.contains(Int(b.index)) { b.index = UInt8(opts.first ?? 0) }
                }
                drafts[slot] = b
            })
    }

    // MARK: Target groups in a binding (caps v9)

    /// What a targeted binding or macro step points at.  One selection type for
    /// the merged channel/group picker, so the UI never asks the user to set a
    /// flag before choosing a target.
    enum CsTargetChoice: Hashable {
        case channel(Int)
        case group(Int)
    }

    /// Group slots whose channel space matches what the noun targets
    /// (groups+macros spec §1.1).  A band noun addresses DSP channels, so it
    /// takes a DSP_CH group.
    private func compatibleGroups(forNoun noun: Int) -> [Int] {
        guard let nd = nounDesc(noun), nd.isTargeted else { return [] }
        let wanted = nd.targetKind == CS_TARGET_DSP_BAND ? CS_TARGET_DSP_CH : nd.targetKind
        return (0..<vm.csGroupCount).filter { g in
            let grp = vm.csGroups[g]
            return grp.isConfigured && grp.targetKind == wanted
        }
    }

    /// "Front Pair (2 ch)" for the group picker.  Abbreviated because the
    /// picker is `.fixedSize()`, so every label sets the row's width.
    private func groupMenuLabel(_ g: Int) -> String {
        guard vm.csGroups.indices.contains(g) else { return "Group \(g + 1)" }
        let grp = vm.csGroups[g]
        guard grp.isConfigured else { return "\(vm.csGroupName(g)) (empty)" }
        return "\(vm.csGroupName(g)) (\(grp.memberCount) ch)"
    }

    /// The merged channel/group selection for a binding.  Switching between the
    /// two kinds rewrites both `target` and CS_FLAG_GROUP together, and drops
    /// the two group modifier flags on the way out - they exist only while the
    /// binding addresses a group, and the firmware rejects the whole binding if
    /// one is left set.
    private func targetChoiceBinding(_ slot: Int) -> Binding<CsTargetChoice> {
        Binding(
            get: {
                let b = drafts[slot]
                return b.flags & CS_FLAG_GROUP != 0
                    ? .group(Int(b.target)) : .channel(Int(b.target))
            },
            set: { choice in
                var b = drafts[slot]
                switch choice {
                case .channel(let c):
                    b.flags &= ~(CS_FLAG_GROUP | CS_FLAG_LINK_ABS | CS_FLAG_GROUP_ALL)
                    b.target = UInt8(c)
                case .group(let g):
                    b.flags |= CS_FLAG_GROUP
                    b.target = UInt8(g)
                }
                // A group's bands are only those every member shares, so the
                // band can stop being valid when the target changes.
                if nounDesc(Int(b.noun))?.hasBand == true {
                    let opts = bandOptions(noun: Int(b.noun), target: Int(b.target),
                                           grouped: b.flags & CS_FLAG_GROUP != 0)
                    if !opts.contains(Int(b.index)) { b.index = UInt8(opts.first ?? 0) }
                }
                drafts[slot] = b
            })
    }

    private func indexBinding(_ slot: Int) -> Binding<Int> {
        Binding(
            get: { Int(drafts[slot].index) },
            set: { var nb = drafts[slot]; nb.index = UInt8($0); drafts[slot] = nb })
    }

    // MARK: Pin rows

    @ViewBuilder
    private func pinRows(_ slot: Int) -> some View {
        let type = Int(drafts[slot].type)
        let twoPin = (typeDesc(type)?.pinCount ?? 1) >= 2
        let adc = (typeDesc(type)?.pinClass ?? 0) == CS_PINCLASS_ADC
        if twoPin {
            csPinRow(slot, title: "GPIO A", detail: "Encoder channel A.",
                     icon: "a.circle", isSecond: false, adc: adc)
            csPinRow(slot, title: "GPIO B", detail: "Encoder channel B.",
                     icon: "b.circle", isSecond: true, adc: adc)
        } else {
            csPinRow(slot, title: "GPIO", detail: pinDetail(type),
                     icon: "cable.connector", isSecond: false, adc: adc)
        }
    }

    @ViewBuilder
    private func csPinRow(_ slot: Int, title: String, detail: String,
                          icon: String, isSecond: Bool, adc: Bool) -> some View {
        let type = Int(drafts[slot].type)
        let current = isSecond ? drafts[slot].gpio1 : drafts[slot].gpio0
        settingRow(title: title, detail: detail, icon: icon) {
            PinPopUpButton(choices: pinCandidates(slot: slot, type: type, isSecond: isSecond),
                           selection: current == CS_GPIO_UNUSED ? nil : current,
                           enabled: vm.pinEditUnavailableReason(.controlSurface) == nil) { newPin in
                var nb = drafts[slot]
                if isSecond { nb.gpio1 = newPin } else { nb.gpio0 = newPin }
                drafts[slot] = nb
            }
            .help(vm.pinEditUnavailableReason(.controlSurface) ?? "")
            .frame(width: 92)
        }
    }

    // MARK: Value / step / range operands

    @ViewBuilder
    private func operandRows(_ slot: Int) -> some View {
        let b = drafts[slot]
        let noun = Int(b.noun)
        let action = Int(b.action)
        // PAGE_VALUE takes its unit, step law and range from whatever page is
        // on screen, so there is nothing to set here.
        let kind = noun == CS_NOUN_PAGE_VALUE ? UInt8(255) : (nounDesc(noun)?.kind ?? CS_KIND_BOOL)

        switch action {
        case CS_ACT_ADJUST:
            if kind == CS_KIND_CONTINUOUS {
                csSpanRows(slot, title: "Limit Range",
                           loDetail: "Level at the fully counter-clockwise position.",
                           hiDetail: "Level at the fully clockwise position.")
            }
        case CS_ACT_STEP, CS_ACT_INC, CS_ACT_DEC:
            if kind == CS_KIND_CONTINUOUS {
                csStepRow(slot)
            } else if kind == CS_KIND_ENUM {
                enumStepRow(slot)
            }
        case CS_ACT_SET, CS_ACT_MOMENTARY:
            let verb = action == CS_ACT_MOMENTARY ? "Hold Value" : "Set To"
            if kind == CS_KIND_CONTINUOUS {
                csValueRow(slot, title: verb, detail: "Level each press applies.")
            } else if kind == CS_KIND_BOOL {
                boolValueRow(slot, title: verb)
            } else if kind == CS_KIND_ENUM {
                enumValueRow(slot, title: verb)
            }
        case CS_ACT_IND_EQUALS:
            if kind == CS_KIND_BOOL {
                boolValueRow(slot, title: "Light When")
            } else if kind == CS_KIND_ENUM {
                enumValueRow(slot, title: "Light When")
            }
        case CS_ACT_IND_ABOVE:
            if kind == CS_KIND_CONTINUOUS {
                csValueRow(slot, title: "Light Above", detail: "Light the LED once the value reaches this.")
            }
        case CS_ACT_IND_LEVEL:
            if kind == CS_KIND_CONTINUOUS {
                csSpanRows(slot, title: "Brightness Range",
                           loDetail: "Value mapped to the LED fully off.",
                           hiDetail: "Value mapped to the LED fully lit.")
            }
        default:
            EmptyView()
        }
        // Condition timing rides alongside whichever operand row the indicator
        // action drew above (caps v8; a brightness meter has no edge to time).
        if vm.csIndicatorDelaysSupported, csDelaysAllowed(type: Int(b.type), action: action) {
            csDelayRows(slot)
        }
        // The ceiling scales whatever duty the action worked out, so it belongs
        // to the LED rather than to any one action (caps v12).
        if vm.csLedBrightnessSupported, Int(b.type) == CS_TYPE_LED_PWM {
            csBrightnessCeilingRow(slot)
        }
    }

    /// Per-LED brightness ceiling (caps v12, spec §6.6).  The duty is scaled,
    /// not clipped, so a meter keeps its whole sweep and only its top end moves
    /// - which is how a panel of mismatched LEDs is evened out, and how the lot
    /// is dimmed for a dark room.  The wire field's 0 means "unset", identical
    /// in effect to 100, so the box shows 100 for it and only ever writes a
    /// real percentage back.
    @ViewBuilder
    private func csBrightnessCeilingRow(_ slot: Int) -> some View {
        settingRow(title: "Brightness Limit",
                   detail: "Cap on how bright this LED gets, as a share of full. Everything below the cap scales with it.",
                   icon: "sun.min") {
            ValueField(label: "%",
                       value: Float(drafts[slot].baseBright == 0 ? CS_LED_BRIGHT_MAX
                                                                : drafts[slot].baseBright),
                       width: 48, scrollStep: 5, minValue: 1, maxDecimals: 0) { v in
                var nb = drafts[slot]
                nb.baseBright = UInt8(min(Float(CS_LED_BRIGHT_MAX), max(1, v.rounded())))
                drafts[slot] = nb
            }
        }
    }

    /// Whether the firmware accepts on/off delays on this (type, action) pair:
    /// an LED following a boolean condition, and nothing else (spec §6.5).  A
    /// delay left on any other combination is rejected outright, so the editor
    /// clears the fields whenever an edit moves the binding out of this set.
    private func csDelaysAllowed(type: Int, action: Int) -> Bool {
        isAuxType(type)
            || (isIndicatorType(type) && (action == CS_ACT_IND_EQUALS || action == CS_ACT_IND_ABOVE))
    }

    /// Indicator condition timing (caps v8, spec §6.5): the raw condition must
    /// hold continuously for the delay before the LED follows it, like a PLC
    /// TON/TOF timer, so a brief blip neither lights nor extinguishes it.  The
    /// filter runs on the logical condition, ahead of the invert flag, so the
    /// two keep their meaning on active-low wiring.
    @ViewBuilder
    private func csDelayRows(_ slot: Int) -> some View {
        csDelayRow(slot, title: "Turn-On Delay", keyPath: \.onDelay,
                   detail: "Hold off until the condition has been true this long. Any interruption restarts the wait.",
                   icon: "hourglass.bottomhalf.filled")
        csDelayRow(slot, title: "Turn-Off Delay", keyPath: \.offDelay,
                   detail: "Stay lit until the condition has been false this long - long enough to hold an amplifier trigger on through quiet passages.",
                   icon: "hourglass.tophalf.filled")
        // Applying releases and re-claims the pin, which restarts the filter
        // from "off" (spec §8.2g).  Harmless on a panel LED, but this is the
        // feature people wire to an amplifier's trigger input, where it reads
        // as a power cycle - worth saying next to the delay that implies it.
        if drafts[slot].onDelay != 0 || drafts[slot].offDelay != 0 {
            Text("Applying, reverting, or rebooting briefly releases the pin and restarts the timing from off. Driving an amplifier trigger, that is a power cycle.")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    /// Longest delay the editor can express.  The wire field is 0.1 s units and
    /// tops out at 6553.5 s, but these delays are entered in whole seconds -
    /// tenths mean nothing to "hold the LED through a blip" or "hold the amp on
    /// through a quiet passage" - so the usable ceiling is the whole second
    /// below it.  Derived from the wire constant so the two cannot drift.
    private static let csDelayMaxWholeSeconds = Int(CS_DELAY_MAX_SECONDS)

    /// "109 min 13 s", for the field's detail line.
    private var csDelayMaxText: String {
        "\(Self.csDelayMaxWholeSeconds / 60) min \(Self.csDelayMaxWholeSeconds % 60) s"
    }

    /// Minutes and seconds, both whole.  Two fields rather than one seconds box
    /// because the delays that matter here are minutes long: an amplifier
    /// trigger holding on through ten minutes of silence is 600 in a seconds
    /// box, which is a number you have to work out before you can type it.
    private func csDelayRow(_ slot: Int, title: String,
                            keyPath: WritableKeyPath<CsBinding, UInt16>,
                            detail: String, icon: String) -> some View {
        let total = Int(drafts[slot][keyPath: keyPath]) / 10   // whole seconds
        let mins = total / 60
        let secs = total % 60
        return settingRow(title: title,
                          detail: "\(detail) Up to \(csDelayMaxText).",
                          icon: icon) {
            HStack(alignment: .bottom, spacing: 6) {
                csDelayField(value: mins, width: 34, unit: "m") { v in
                    setDelay(slot, keyPath, seconds: Int(v.rounded()) * 60 + secs)
                }
                csDelayField(value: secs, width: 28, unit: "s") { v in
                    setDelay(slot, keyPath, seconds: mins * 60 + Int(v.rounded()))
                }
            }
        }
    }

    /// Store a delay given in whole seconds.  Seconds are not capped at 59 on
    /// the way in: typing 90 reads as 1 min 30 s and normalizes on redraw,
    /// which is friendlier than refusing it.
    private func setDelay(_ slot: Int, _ keyPath: WritableKeyPath<CsBinding, UInt16>,
                          seconds: Int) {
        let clamped = min(max(0, seconds), Self.csDelayMaxWholeSeconds)
        var nb = drafts[slot]
        nb[keyPath: keyPath] = csEncodeDelay(Float(clamped))
        drafts[slot] = nb
    }

    /// One whole-number box with its unit tucked against the bottom right of
    /// the digits.  ValueField's own label slot is a fixed-width column set to
    /// one side, which is what keeps units aligned down a page of dB and Hz
    /// rows - useful there, far too airy for a minutes-and-seconds pair - so
    /// the box is given no label and the unit is placed here instead.  Boxes
    /// are sized to their contents: minutes reach 109, seconds 59.
    private func csDelayField(value: Int, width: CGFloat, unit: String,
                              onCommit: @escaping (Float) -> Void) -> some View {
        HStack(alignment: .bottom, spacing: 0) {
            ValueField(label: "", value: Float(value), width: width,
                       scrollStep: 1, minValue: 0, maxDecimals: 0, labelWidth: 0,
                       onCommit: onCommit)
            Text(unit)
                .font(.caption2)
                .foregroundColor(.secondary)
                .padding(.bottom, 3)
        }
    }

    /// Unit for a noun (dB / Hz / Q / percent / none), independent of any slot.
    private func unitFor(noun: Int) -> UInt8 {
        nounDesc(noun)?.unit ?? CS_UNIT_DB
    }

    /// A noun's full natural-unit range [lo, hi], independent of any slot.
    private func rangeFor(noun: Int) -> (lo: Float, hi: Float) {
        let nd = nounDesc(noun)
        let unit = nd?.unit ?? CS_UNIT_DB
        return (csDecodeValue(nd?.minQ8 ?? 0, unit: unit), csDecodeValue(nd?.maxQ8 ?? 0, unit: unit))
    }

    /// Unit for the current draft's noun (dB / Hz / Q / percent / none).
    private func nounUnit(_ slot: Int) -> UInt8 { unitFor(noun: Int(drafts[slot].noun)) }

    /// The noun's full natural-unit range [lo, hi].
    private func nounRange(_ slot: Int) -> (lo: Float, hi: Float) { rangeFor(noun: Int(drafts[slot].noun)) }

    /// Optional custom span (rangeMin/rangeMax) with a full-range toggle, used by
    /// pot ADJUST (custom knob span) and PWM LED IND_LEVEL (brightness mapping).
    @ViewBuilder
    private func csSpanRows(_ slot: Int, title: String, loDetail: String, hiDetail: String) -> some View {
        let nd = nounDesc(Int(drafts[slot].noun))
        let unit = nd?.unit ?? CS_UNIT_DB
        let (lo, hi) = nounRange(slot)
        // A custom span is signalled by either range field being non-zero
        // (both zero = the noun's full range).
        let custom = drafts[slot].rangeMin != 0 || drafts[slot].rangeMax != 0
        Toggle(isOn: Binding(
            get: { custom },
            set: { on in
                var nb = drafts[slot]
                if on {
                    nb.rangeMin = nd?.minQ8 ?? 0
                    nb.rangeMax = nd?.maxQ8 ?? 0
                } else {
                    nb.rangeMin = 0
                    nb.rangeMax = 0
                }
                drafts[slot] = nb
            })) {
            settingLabel(title: title,
                         detail: "Map onto a portion of the \(fmtUnit(lo, unit)) to \(fmtUnit(hi, unit)) range.",
                         icon: "arrow.left.and.right")
        }
        .toggleStyle(.switch)

        if custom {
            settingRow(title: "Minimum", detail: loDetail, icon: "arrow.down.to.line") {
                ValueField(label: csUnitSymbol(unit), value: csDecodeValue(drafts[slot].rangeMin, unit: unit),
                           width: 64, scrollStep: unitScrollStep(unit), maxDecimals: unitDecimals(unit)) { v in
                    var nb = drafts[slot]
                    nb.rangeMin = csEncodeValue(min(hi, max(lo, v)), unit: unit)
                    drafts[slot] = nb
                }
            }
            settingRow(title: "Maximum", detail: hiDetail, icon: "arrow.up.to.line") {
                ValueField(label: csUnitSymbol(unit), value: csDecodeValue(drafts[slot].rangeMax, unit: unit),
                           width: 64, scrollStep: unitScrollStep(unit), maxDecimals: unitDecimals(unit)) { v in
                    var nb = drafts[slot]
                    nb.rangeMax = csEncodeValue(min(hi, max(lo, v)), unit: unit)
                    drafts[slot] = nb
                }
            }
        }
    }

    /// Unit-aware step field.  dB / percent / ms step linearly in their unit;
    /// Hz / Q / log ms step multiplicatively, so their step is expressed in octaves.
    @ViewBuilder
    private func csStepRow(_ slot: Int) -> some View {
        let unit = nounUnit(slot)
        let isLog = csUnitIsLog(unit)
        let logMin: Float = 1.0 / 48.0
        let minStep = isLog ? logMin : unitMinStep(unit)
        let cur = drafts[slot].step == 0 ? csDefaultStep(unit) : csDecodeStep(drafts[slot].step, unit: unit)
        settingRow(title: "Step Size",
                   detail: isLog ? "Ratio per detent/press, in octaves." : "Amount added or removed per detent/press.",
                   icon: "plusminus") {
            ValueField(label: isLog ? "oct" : csUnitSymbol(unit),
                       value: cur, width: 64,
                       scrollStep: isLog ? csDefaultStep(unit) : unitScrollStep(unit),
                       minValue: minStep,
                       maxDecimals: isLog ? 3 : unitDecimals(unit)) { v in
                var nb = drafts[slot]
                nb.step = csEncodeStep(max(minStep, v), unit: unit)
                drafts[slot] = nb
            }
        }
    }

    @ViewBuilder
    private func enumStepRow(_ slot: Int) -> some View {
        let maxStep = max(1, Int(nounDesc(Int(drafts[slot].noun))?.enumCount ?? 2) - 1)
        settingRow(title: "Step Size",
                   detail: "Positions advanced per detent/press.",
                   icon: "plusminus") {
            HStack(spacing: 8) {
                Text("\(currentEnumStep(slot))")
                    .font(.body.monospacedDigit())
                    .frame(width: 20, alignment: .trailing)
                Stepper("", value: Binding(
                    get: { currentEnumStep(slot) },
                    set: { var nb = drafts[slot]; nb.step = Int16($0); drafts[slot] = nb }
                ), in: 1...maxStep)
                .labelsHidden()
            }
            .fixedSize()
        }
    }

    private func currentEnumStep(_ slot: Int) -> Int {
        let s = Int(drafts[slot].step)
        return s <= 0 ? 1 : s
    }

    /// Unit-aware single-value field (SET/MOMENTARY target, IND_ABOVE threshold).
    @ViewBuilder
    private func csValueRow(_ slot: Int, title: String, detail: String) -> some View {
        let unit = nounUnit(slot)
        let (lo, hi) = nounRange(slot)
        // A threshold parked on the range floor compares true even in silence,
        // so the LED never goes out (spec §8.2g).  The floor is a legal value,
        // so say what it does rather than refuse it: on a meter noun the floor
        // doubles as "no signal", which makes this an easy trap to walk into.
        let atFloor = Int(drafts[slot].action) == CS_ACT_IND_ABOVE
            && drafts[slot].value <= (nounDesc(Int(drafts[slot].noun))?.minQ8 ?? Int16.min)
        let range = "(\(fmtUnit(lo, unit)) to \(fmtUnit(hi, unit)))."
        settingRow(title: title,
                   detail: atFloor
                       ? "\(detail) \(range) At the \(fmtUnit(lo, unit)) floor this is always true, so the LED stays lit."
                       : "\(detail) \(range)",
                   icon: "target") {
            ValueField(label: csUnitSymbol(unit),
                       value: csDecodeValue(drafts[slot].value, unit: unit),
                       width: 64, scrollStep: unitScrollStep(unit), maxDecimals: unitDecimals(unit)) { v in
                var nb = drafts[slot]
                nb.value = csEncodeValue(min(hi, max(lo, v)), unit: unit)
                drafts[slot] = nb
            }
        }
    }

    @ViewBuilder
    private func boolValueRow(_ slot: Int, title: String) -> some View {
        let noun = Int(drafts[slot].noun)
        settingRow(title: title,
                   detail: title == "Light When" ? "Light the LED when the function is in this state."
                                                  : "The state a press applies.",
                   icon: "switch.2") {
            Picker("", selection: Binding(
                get: { drafts[slot].value != 0 },
                set: { var nb = drafts[slot]; nb.value = $0 ? 1 : 0; drafts[slot] = nb })) {
                Text(boolLabel(noun, on: true)).tag(true)
                Text(boolLabel(noun, on: false)).tag(false)
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    @ViewBuilder
    private func enumValueRow(_ slot: Int, title: String) -> some View {
        let noun = Int(drafts[slot].noun)
        let count = Int(nounDesc(noun)?.enumCount ?? 1)
        settingRow(title: title,
                   detail: title == "Light When" ? "Light the LED for this selection."
                                                  : "The selection a press applies.",
                   icon: "list.number") {
            Picker("", selection: Binding(
                get: { Int(drafts[slot].value) },
                set: { var nb = drafts[slot]; nb.value = Int16($0); drafts[slot] = nb })) {
                ForEach(Array(0..<max(1, count)), id: \.self) { i in
                    Text(enumValueLabel(noun: noun, value: i)).tag(i)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    // MARK: Flag toggles

    @ViewBuilder
    private func flagRows(_ slot: Int) -> some View {
        let b = drafts[slot]
        let type = Int(b.type)
        let action = Int(b.action)
        let kind = nounDesc(Int(b.noun))?.kind ?? CS_KIND_BOOL
        let isEnumStep = kind == CS_KIND_ENUM &&
            (action == CS_ACT_STEP || action == CS_ACT_INC || action == CS_ACT_DEC)

        if type == CS_TYPE_POT || type == CS_TYPE_ENCODER {
            flagToggle(slot, CS_FLAG_REVERSE,
                       title: "Reverse Direction",
                       detail: type == CS_TYPE_POT ? "Clockwise decreases the value."
                                                   : "Clockwise steps down.",
                       icon: "arrow.left.arrow.right")
        }
        // Acceleration: encoders only (fast rotation multiplies the step).
        if type == CS_TYPE_ENCODER {
            flagToggle(slot, CS_FLAG_ACCEL,
                       title: "Acceleration",
                       detail: "Fast spins move in larger steps; slow spins stay fine.",
                       icon: "hare")
        }
        if isEnumStep {
            flagToggle(slot, CS_FLAG_WRAP,
                       title: "Wrap Around",
                       detail: "Step past the last position back to the first.",
                       icon: "arrow.triangle.2.circlepath")
        }
        // Auto-repeat: a button INC/DEC bound to the plain press gesture.
        if type == CS_TYPE_BUTTON && (action == CS_ACT_INC || action == CS_ACT_DEC)
            && b.event == CS_EVENT_PRESS {
            flagToggle(slot, CS_FLAG_REPEAT,
                       title: "Repeat While Held",
                       detail: "After holding ~0.4 s the press repeats automatically.",
                       icon: "repeat")
        }
        // Group modifiers (caps v9).  Both require GROUP and each is legal for
        // exactly one shape of control, which is why they appear only there:
        // ADJUST is the sole action where the two link laws differ (SET is
        // inherently identical, STEP inherently relative), and an any/all
        // choice needs a boolean condition to combine.
        if b.flags & CS_FLAG_GROUP != 0 {
            if action == CS_ACT_ADJUST && kind == CS_KIND_CONTINUOUS {
                flagToggle(slot, CS_FLAG_LINK_ABS,
                           title: "Match Members Exactly",
                           detail: "Drive every member to the same value. Off keeps the offsets between them, moving the group's average to the knob.",
                           icon: "equal.square")
            }
            if action == CS_ACT_IND_EQUALS || action == CS_ACT_IND_ABOVE {
                flagToggle(slot, CS_FLAG_GROUP_ALL,
                           title: "Require Every Member",
                           detail: "Light only when all members match. Off lights when any one does.",
                           icon: "checklist")
            }
        }
        flagToggle(slot, CS_FLAG_INVERT,
                   title: invertTitle(type),
                   detail: invertDetail(type),
                   icon: "bolt")
    }

    @ViewBuilder
    private func flagToggle(_ slot: Int, _ mask: UInt8, title: String, detail: String, icon: String) -> some View {
        Toggle(isOn: Binding(
            get: { (drafts[slot].flags & mask) != 0 },
            set: { on in
                var nb = drafts[slot]
                if on { nb.flags |= mask } else { nb.flags &= ~mask }
                drafts[slot] = nb
            })) {
            settingLabel(title: title, detail: detail, icon: icon)
        }
        .toggleStyle(.switch)
    }

    // MARK: Apply row

    @ViewBuilder
    private func applyRow(_ slot: Int) -> some View {
        // This one Apply/Revert acts on the whole component, including - for an
        // IR receiver - every staged remote-button edit nested inside it.
        let dirty = slotDirty(slot)
        let applying = applyingSlot == slot
        let status = slotMessages[slot]
        HStack(spacing: 8) {
            // An expanded IR receiver puts "Add Remote Button" on this same row
            // rather than a line of its own.
            if Int(drafts[slot].type) == CS_TYPE_IR && expandedSlots.contains(slot) {
                addRemoteButton
            }
            // The card header's status pill now conveys applied / Pending state,
            // so this row surfaces only an apply failure.
            if let status = status, status.isError, !dirty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .font(.caption)
                Text(status.message)
                    .font(.caption)
                    .foregroundColor(.orange)
            }
            Spacer(minLength: 8)
            if applying { ProgressView().controlSize(.small) }
            Button("Revert") {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    drafts[slot] = vm.csBindings[slot]
                    nameEdits[slot] = nil   // drop the staged rename too
                    // Drop staged remote-button edits for an IR receiver as well.
                    if Int(drafts[slot].type) == CS_TYPE_IR {
                        for sub in 0..<min(irDrafts.count, vm.csIrCommands.count) {
                            irDrafts[sub] = vm.csIrCommands[sub]
                        }
                        subMessages.removeAll()
                    }
                }
                slotMessages[slot] = nil
            }
            .buttonStyle(.plain)
            .foregroundColor(dirty ? .accentColor : .secondary.opacity(0.5))
            .disabled(!dirty || applying)
            Button("Apply") { applySlot(slot) }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!dirty || applying || csBusy || !vm.isDeviceConnected || bindingWiredOnly)
                .help(bindingWiredOnly ? DeviceLinkStatus.wiredOnlyHelp : "")
        }
    }

    private func applySlot(_ slot: Int) {
        let binding = drafts[slot]
        let bindingChanged = binding != vm.csBindings[slot]
        let nameToApply = stagedName(slot)   // nil when the rename is a no-op
        // For an IR receiver, gather the learned remote-button drafts that differ
        // from the device so this one Apply pushes them alongside the receiver.
        let irToApply: [(sub: Int, cmd: IrCommand)] = Int(binding.type) == CS_TYPE_IR
            ? (0..<min(irDrafts.count, vm.csIrCommands.count)).compactMap { sub in
                let d = irDrafts[sub]
                guard d != vm.csIrCommands[sub], d.isConfigured || vm.csIrCommands[sub].isConfigured
                else { return nil }
                return (sub, d)
            }
            : []
        applyingSlot = slot
        coordinator.beginCsOperation()
        slotMessages[slot] = nil
        DispatchQueue.global(qos: .userInitiated).async {
            // Push the binding, the staged name, then each dirty remote button;
            // stop reporting on the first failure.
            var status: UInt8 = PIN_CONFIG_SUCCESS
            if bindingChanged {
                status = vm.setCsBinding(slot: slot, binding: binding)
            }
            if let name = nameToApply, status == PIN_CONFIG_SUCCESS {
                status = vm.setCsName(slot: slot, name: name)
            }
            for item in irToApply where status == PIN_CONFIG_SUCCESS {
                status = vm.setCsIrCommand(sub: item.sub, command: item.cmd)
            }
            DispatchQueue.main.async {
                applyingSlot = nil
                coordinator.endCsOperation()
                let msg = statusMessage(status)
                if status == PIN_CONFIG_SUCCESS {
                    drafts[slot] = vm.csBindings[slot]
                    nameEdits[slot] = nil   // staged name is now live (or unchanged)
                    for item in irToApply {
                        irDrafts[item.sub] = vm.csIrCommands[item.sub]
                        subMessages[item.sub] = nil
                    }
                } else {
                    // Keep the rejected draft.  Re-seeding from the device
                    // would restore an empty slot for a control that was never
                    // applied, so the card would vanish - taking this very
                    // error message with it, and reading as "adding it flashed
                    // and did nothing".  Left in place, the user can see what
                    // was wrong, fix the pins or model, and apply again.
                }
                // Success is shown by the status pill (Active); keep a message
                // only when the apply failed.
                slotMessages[slot] = msg.isError ? msg : nil
            }
        }
    }

    // MARK: IR remote command table (spec §2.7 / §3.6)
    //
    // The IR receiver is one container binding; its remote buttons are separate
    // 16-byte IrCommand sub-slots, device-global (16 of them since caps v6, 8
    // before; the live count comes from caps.maxIrCommands).  Each is a
    // button-shaped command (noun/action/target/value/step) fired by a learned
    // protocol+code instead of a GPIO edge.

    /// IR command sub-slots the device exposes (0 on a pre-v3 device).
    private var maxSubs: Int { min(Int(vm.csCaps.maxIrCommands), CS_MAX_IR_COMMANDS) }

    /// True when a sub-slot holds a started draft or a live command.
    private func subOccupied(_ sub: Int) -> Bool {
        (sub < irDrafts.count && irDrafts[sub] != IrCommand())
            || (sub < vm.csIrCommands.count && vm.csIrCommands[sub].isConfigured)
    }

    private var visibleSubs: [Int] { (0..<maxSubs).filter { subOccupied($0) } }
    private var firstFreeSub: Int? { (0..<maxSubs).first { !subOccupied($0) } }

    /// Nouns an IR remote button can drive (button action repertoire).
    private var irNouns: [Int] { validNouns(forType: CS_TYPE_IR) }

    /// Reset an IR command's value/step to sensible defaults for its action+kind;
    /// leaves the learned protocol/code and target/index intact.
    private func defaultIrOperands(for command: IrCommand) -> IrCommand {
        var c = command
        let nd = nounDesc(Int(c.noun))
        let action = Int(c.action)
        // PAGE_VALUE reads as a 1-value enum but resolves its item at event
        // time; the firmware requires its value and step to stay zero.
        let kind = Int(c.noun) == CS_NOUN_PAGE_VALUE ? UInt8(255) : (nd?.kind ?? CS_KIND_BOOL)
        c.value = 0; c.step = 0; c.flags = 0
        switch action {
        case CS_ACT_INC, CS_ACT_DEC:
            if kind == CS_KIND_ENUM { c.step = 1 }
        case CS_ACT_SET, CS_ACT_MOMENTARY:
            if kind == CS_KIND_CONTINUOUS { c.value = nd?.maxQ8 ?? 0 }
            else if kind == CS_KIND_BOOL { c.value = 1 }
        default:
            break
        }
        return c
    }

    /// The learned-command table shown under an applied IR receiver card.
    @ViewBuilder
    private func irCommandsSection(_ slot: Int) -> some View {
        let receiverLive = vm.csStatus.isSlotActive(slot)
        VStack(alignment: .leading, spacing: 10) {
            Divider().padding(.vertical, 2)
            HStack {
                settingLabel(title: "Remote Buttons",
                             detail: "Learn buttons on any remote and bind each to a function.",
                             icon: "av.remote")
                Spacer()
                Text("\(visibleSubs.count)/\(maxSubs)")
                    .font(.caption).foregroundColor(.secondary)
            }
            if !receiverLive {
                Text("Apply the receiver above before learning remote buttons.")
                    .font(.caption2).foregroundColor(.secondary)
            }
            ForEach(visibleSubs, id: \.self) { sub in
                irCommandCard(sub, receiverLive: receiverLive)
            }
            // "Add Remote Button" shares the receiver's Apply/Revert row (see
            // applyRow) rather than taking a line of its own.
        }
    }

    /// The "Add Remote Button" control, shared onto the IR receiver's Apply row.
    @ViewBuilder
    private var addRemoteButton: some View {
        Button { addIrCommand() } label: {
            Text("Add Remote Button")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(firstFreeSub == nil || !vm.isDeviceConnected)
    }

    @ViewBuilder
    private func irCommandCard(_ sub: Int, receiverLive: Bool) -> some View {
        let c = irDrafts[sub]
        let learning = learningSub == sub
        let expanded = expandedSubs.contains(sub)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button { toggleExpandedSub(sub) } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 12, height: 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(expanded ? "Collapse" : "Expand")

                irCodeChip(sub)
                // Collapsed cards need enough to tell buttons apart: the learned
                // code chip plus a plain-language summary of what it does.
                if !expanded && c.isConfigured {
                    Text(irVerbPhrase(c))
                        .font(.caption).foregroundColor(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if learning {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { cancelLearn() }
                        .buttonStyle(.borderless).controlSize(.small)
                } else {
                    Button {
                        startLearn(sub)
                    } label: {
                        Text(c.isConfigured ? "Re-learn" : "Learn Button")
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(!receiverLive || !vm.isDeviceConnected || learningSub != nil || csBusy)
                }
                Button(role: .destructive) { removeIrCommand(sub) } label: {
                    Image(systemName: "trash").font(.system(size: 11))
                }
                .buttonStyle(.borderless).foregroundColor(.secondary)
                .disabled(applyingSub == sub || learning)
            }
            if learning, let lm = learnMessage {
                Text(lm).font(.caption2).foregroundColor(.secondary)
            }

            if expanded {
                irNounRow(sub)
                irTargetRows(sub)
                if validActions(type: CS_TYPE_IR, noun: Int(c.noun)).count > 1 { irActionRow(sub) }
                irOperandRows(sub)
                irFlagRows(sub)
                // Learn-flow feedback (e.g. "Learned a NEC code").  Applying is
                // done by the receiver's single Apply, not per button.
                if !learning, let msg = subMessages[sub] {
                    HStack(spacing: 6) {
                        Image(systemName: msg.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundColor(msg.isError ? .orange : .green).font(.caption)
                        Text(msg.message).font(.caption).foregroundColor(msg.isError ? .orange : .secondary)
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.06)))
    }

    private func toggleExpandedSub(_ sub: Int) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            if expandedSubs.contains(sub) { expandedSubs.remove(sub) }
            else { expandedSubs.insert(sub) }
        }
    }

    /// One-line summary of a learned remote button's action, for the collapsed
    /// card (mirrors `verbPhrase` for component bindings).
    private func irVerbPhrase(_ c: IrCommand) -> String {
        if Int(c.noun) == CS_NOUN_DISPLAY_PAGE {
            switch Int(c.action) {
            case CS_ACT_INC: return "Show the next page"
            case CS_ACT_DEC: return "Show the previous page"
            case CS_ACT_SET: return "Show a set page"
            default:         return "Show Page"
            }
        }
        if Int(c.noun) == CS_NOUN_PAGE_VALUE {
            let gated = vm.csDisplayCfg.flags & CS_DCFG_EDIT_GATED != 0
            switch Int(c.action) {
            case CS_ACT_INC:    return gated ? "Next page, or value up when armed" : "Shown value up"
            case CS_ACT_DEC:    return gated ? "Previous page, or value down when armed" : "Shown value down"
            case CS_ACT_TOGGLE: return "Toggle the shown value (on/off pages only)"
            default:            return "Browse/Adjust"
            }
        }
        let noun = nounName(Int(c.noun), forType: CS_TYPE_IR) + irTargetSuffix(c)
        let isEnum = (nounDesc(Int(c.noun))?.kind ?? CS_KIND_BOOL) == CS_KIND_ENUM
        switch Int(c.action) {
        case CS_ACT_INC:       return isEnum ? "Next \(noun)" : "Raise \(noun)"
        case CS_ACT_DEC:       return isEnum ? "Previous \(noun)" : "Lower \(noun)"
        case CS_ACT_TOGGLE:    return "Toggle \(noun)"
        case CS_ACT_SET:       return "Set \(noun)"
        case CS_ACT_MOMENTARY: return "Hold \(noun)"
        case CS_ACT_TRIGGER:   return noun   // the noun carries the verb
        default:               return noun
        }
    }

    /// " (Output 1)" / " (Band 3)" suffix for a targeted IR command's summary.
    private func irTargetSuffix(_ c: IrCommand) -> String {
        guard let nd = nounDesc(Int(c.noun)), nd.isTargeted else { return "" }
        var s = " (\(targetName(nd, Int(c.target)))"
        if nd.hasBand { s += ", \(bandName(Int(c.index)))" }
        return s + ")"
    }

    /// The learned protocol + code chip (or a "not learned yet" placeholder).
    @ViewBuilder
    private func irCodeChip(_ sub: Int) -> some View {
        let c = irDrafts[sub]
        if c.isConfigured {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green).font(.caption)
                Text("\(csIrProtocolName(c.proto)) \(String(format: "0x%08X", c.code))")
                    .font(.caption.monospaced())
            }
        } else {
            HStack(spacing: 5) {
                Image(systemName: "circle.dashed").foregroundColor(.secondary).font(.caption)
                Text("Not learned").font(.caption).foregroundColor(.secondary)
            }
        }
    }

    // MARK: IR command editor rows (button-shaped; write to irDrafts[sub])

    @ViewBuilder
    private func irNounRow(_ sub: Int) -> some View {
        let current = Int(irDrafts[sub].noun)
        let groups = nounGroups(forType: CS_TYPE_IR)
        settingRow(title: "Controls",
                   detail: "The device function this remote button drives.",
                   icon: "slider.horizontal.3") {
            Menu {
                if groups.count <= 1 {
                    ForEach(groups.first?.nouns ?? [], id: \.self) { n in
                        irNounMenuItem(sub, n, current: current, in: nil)
                    }
                } else {
                    ForEach(groups, id: \.cat.name) { group in
                        Menu(group.cat.name) {
                            ForEach(group.nouns, id: \.self) { n in
                                irNounMenuItem(sub, n, current: current, in: group.cat)
                            }
                        }
                    }
                }
            } label: {
                Text(nounName(current, forType: CS_TYPE_IR))
            }
            .menuStyle(.button).fixedSize()
        }
    }

    @ViewBuilder
    private func irNounMenuItem(_ sub: Int, _ noun: Int, current: Int, in cat: NounCategory?) -> some View {
        let label = nounMenuLabel(noun, forType: CS_TYPE_IR, in: cat)
        return Button { setIrNoun(sub, noun) } label: {
            if noun == current {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }

    private func setIrNoun(_ sub: Int, _ noun: Int) {
        guard noun != Int(irDrafts[sub].noun) else { return }
        var c = irDrafts[sub]
        c.noun = UInt8(noun); c.target = 0; c.index = 0
        let acts = validActions(type: CS_TYPE_IR, noun: noun)
        if !acts.contains(Int(c.action)) { c.action = UInt8(defaultAction(type: CS_TYPE_IR, noun: noun)) }
        irDrafts[sub] = defaultIrOperands(for: c)
    }

    @ViewBuilder
    private func irActionRow(_ sub: Int) -> some View {
        let noun = Int(irDrafts[sub].noun)
        settingRow(title: "On Press", detail: "What pressing the remote button does.", icon: "hand.tap") {
            Picker("", selection: Binding(
                get: { Int(irDrafts[sub].action) },
                set: { newAction in
                    guard newAction != Int(irDrafts[sub].action) else { return }
                    var c = irDrafts[sub]; c.action = UInt8(newAction)
                    irDrafts[sub] = defaultIrOperands(for: c)
                })) {
                ForEach(validActions(type: CS_TYPE_IR, noun: noun), id: \.self) { a in
                    Text(actionName(a, noun: noun)).tag(a)
                }
            }
            .labelsHidden().fixedSize()
        }
    }

    @ViewBuilder
    private func irTargetRows(_ sub: Int) -> some View {
        if let nd = nounDesc(Int(irDrafts[sub].noun)), nd.isTargeted {
            // Caps v10 lets a remote key address a group, which is what closes
            // the v9 gap where grouped volume from a remote needed a macro per
            // press.  Same merged picker a binding gets.
            let grouped = irDrafts[sub].flags & CS_FLAG_GROUP != 0
            let usable = vm.csIrGroupsSupported ? compatibleGroups(forNoun: Int(irDrafts[sub].noun)) : []
            settingRow(title: usable.isEmpty && !grouped ? targetNoun(nd) : "Channel or Group",
                       detail: usable.isEmpty && !grouped
                           ? "Which \(targetNoun(nd).lowercased()) this affects."
                           : "Which channel, or named set of channels, this affects.",
                       icon: grouped ? "rectangle.3.group" : "square.stack.3d.up") {
                Picker("", selection: Binding<CsTargetChoice>(
                    get: {
                        let c = irDrafts[sub]
                        return c.flags & CS_FLAG_GROUP != 0 ? .group(Int(c.target)) : .channel(Int(c.target))
                    },
                    set: { choice in
                        var c = irDrafts[sub]
                        switch choice {
                        case .channel(let t): c.flags &= ~CS_FLAG_GROUP; c.target = UInt8(t)
                        case .group(let g):   c.flags |= CS_FLAG_GROUP;  c.target = UInt8(g)
                        }
                        if nounDesc(Int(c.noun))?.hasBand == true {
                            let opts = bandOptions(noun: Int(c.noun), target: Int(c.target),
                                                   grouped: c.flags & CS_FLAG_GROUP != 0)
                            if !opts.contains(Int(c.index)) { c.index = UInt8(opts.first ?? 0) }
                        }
                        irDrafts[sub] = c
                    })) {
                    Section(targetNounPlural(nd)) {
                        ForEach(targetChoices(nd, noun: Int(irDrafts[sub].noun)), id: \.self) { t in
                            Text(targetName(nd, t)).tag(CsTargetChoice.channel(t))
                        }
                    }
                    if !usable.isEmpty {
                        Section("Groups") {
                            ForEach(usable, id: \.self) { g in
                                Text(groupMenuLabel(g)).tag(CsTargetChoice.group(g))
                            }
                        }
                    }
                    if grouped, !usable.contains(Int(irDrafts[sub].target)) {
                        Text(groupMenuLabel(Int(irDrafts[sub].target)))
                            .tag(CsTargetChoice.group(Int(irDrafts[sub].target)))
                    }
                }
                .labelsHidden().fixedSize()
            }
            if nd.hasBand {
                let bands = bandOptions(noun: Int(irDrafts[sub].noun),
                                        target: Int(irDrafts[sub].target), grouped: grouped)
                settingRow(title: "Band", detail: "Which filter band this affects.", icon: "waveform.path.ecg") {
                    Picker("", selection: Binding(
                        get: { Int(irDrafts[sub].index) },
                        set: { var c = irDrafts[sub]; c.index = UInt8($0); irDrafts[sub] = c })) {
                        ForEach(bands, id: \.self) { band in Text(bandName(band)).tag(band) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
    }

    @ViewBuilder
    private func irOperandRows(_ sub: Int) -> some View {
        let c = irDrafts[sub]
        let noun = Int(c.noun)
        let action = Int(c.action)
        // PAGE_VALUE takes everything from the page on screen (see operandRows).
        let kind = noun == CS_NOUN_PAGE_VALUE ? UInt8(255) : (nounDesc(noun)?.kind ?? CS_KIND_BOOL)
        switch action {
        case CS_ACT_INC, CS_ACT_DEC:
            if kind == CS_KIND_CONTINUOUS { irStepRow(sub) }
            else if kind == CS_KIND_ENUM { irEnumStepRow(sub) }
        case CS_ACT_SET, CS_ACT_MOMENTARY:
            let verb = action == CS_ACT_MOMENTARY ? "Hold Value" : "Set To"
            if kind == CS_KIND_CONTINUOUS { irValueRow(sub, title: verb) }
            else if kind == CS_KIND_BOOL { irBoolValueRow(sub, title: verb) }
            else if kind == CS_KIND_ENUM { irEnumValueRow(sub, title: verb) }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func irStepRow(_ sub: Int) -> some View {
        let unit = unitFor(noun: Int(irDrafts[sub].noun))
        let isLog = csUnitIsLog(unit)
        let logMin: Float = 1.0 / 48.0
        let minStep = isLog ? logMin : unitMinStep(unit)
        let cur = irDrafts[sub].step == 0 ? csDefaultStep(unit) : csDecodeStep(irDrafts[sub].step, unit: unit)
        settingRow(title: "Step Size",
                   detail: isLog ? "Ratio per press, in octaves." : "Amount added or removed per press.",
                   icon: "plusminus") {
            ValueField(label: isLog ? "oct" : csUnitSymbol(unit), value: cur, width: 64,
                       scrollStep: isLog ? csDefaultStep(unit) : unitScrollStep(unit),
                       minValue: minStep,
                       maxDecimals: isLog ? 3 : unitDecimals(unit)) { v in
                var c = irDrafts[sub]
                c.step = csEncodeStep(max(minStep, v), unit: unit)
                irDrafts[sub] = c
            }
        }
    }

    @ViewBuilder
    private func irEnumStepRow(_ sub: Int) -> some View {
        let maxStep = max(1, Int(nounDesc(Int(irDrafts[sub].noun))?.enumCount ?? 2) - 1)
        settingRow(title: "Step Size", detail: "Positions advanced per press.", icon: "plusminus") {
            HStack(spacing: 8) {
                Text("\(irEnumStep(sub))")
                    .font(.body.monospacedDigit()).frame(width: 20, alignment: .trailing)
                Stepper("", value: Binding(
                    get: { irEnumStep(sub) },
                    set: { var c = irDrafts[sub]; c.step = Int16($0); irDrafts[sub] = c }), in: 1...maxStep)
                    .labelsHidden()
            }
            .fixedSize()
        }
    }

    private func irEnumStep(_ sub: Int) -> Int { let s = Int(irDrafts[sub].step); return s <= 0 ? 1 : s }

    @ViewBuilder
    private func irValueRow(_ sub: Int, title: String) -> some View {
        let unit = unitFor(noun: Int(irDrafts[sub].noun))
        let (lo, hi) = rangeFor(noun: Int(irDrafts[sub].noun))
        settingRow(title: title,
                   detail: "Level each press applies (\(fmtUnit(lo, unit)) to \(fmtUnit(hi, unit))).",
                   icon: "target") {
            ValueField(label: csUnitSymbol(unit), value: csDecodeValue(irDrafts[sub].value, unit: unit),
                       width: 64, scrollStep: unitScrollStep(unit), maxDecimals: unitDecimals(unit)) { v in
                var c = irDrafts[sub]; c.value = csEncodeValue(min(hi, max(lo, v)), unit: unit); irDrafts[sub] = c
            }
        }
    }

    @ViewBuilder
    private func irBoolValueRow(_ sub: Int, title: String) -> some View {
        let noun = Int(irDrafts[sub].noun)
        settingRow(title: title, detail: "The state a press applies.", icon: "switch.2") {
            Picker("", selection: Binding(
                get: { irDrafts[sub].value != 0 },
                set: { var c = irDrafts[sub]; c.value = $0 ? 1 : 0; irDrafts[sub] = c })) {
                Text(boolLabel(noun, on: true)).tag(true)
                Text(boolLabel(noun, on: false)).tag(false)
            }
            .labelsHidden().fixedSize()
        }
    }

    @ViewBuilder
    private func irEnumValueRow(_ sub: Int, title: String) -> some View {
        let noun = Int(irDrafts[sub].noun)
        let count = Int(nounDesc(noun)?.enumCount ?? 1)
        settingRow(title: title, detail: "The selection a press applies.", icon: "list.number") {
            Picker("", selection: Binding(
                get: { Int(irDrafts[sub].value) },
                set: { var c = irDrafts[sub]; c.value = Int16($0); irDrafts[sub] = c })) {
                ForEach(Array(0..<max(1, count)), id: \.self) { i in Text(enumValueLabel(noun: noun, value: i)).tag(i) }
            }
            .labelsHidden().fixedSize()
        }
    }

    @ViewBuilder
    private func irFlagRows(_ sub: Int) -> some View {
        let c = irDrafts[sub]
        let noun = Int(c.noun)
        let action = Int(c.action)
        let kind = nounDesc(noun)?.kind ?? CS_KIND_BOOL
        let isEnumStep = kind == CS_KIND_ENUM && (action == CS_ACT_INC || action == CS_ACT_DEC)
        if isEnumStep {
            irFlagToggle(sub, CS_FLAG_WRAP, title: "Wrap Around",
                         detail: "Step past the last position back to the first.",
                         icon: "arrow.triangle.2.circlepath")
        }
        if action == CS_ACT_INC || action == CS_ACT_DEC {
            irFlagToggle(sub, CS_FLAG_REPEAT, title: "Repeat While Held",
                         detail: "Holding the remote button repeats the step.",
                         icon: "repeat")
        }
    }

    private func irFlagToggle(_ sub: Int, _ mask: UInt8, title: String, detail: String, icon: String) -> some View {
        Toggle(isOn: Binding(
            get: { (irDrafts[sub].flags & mask) != 0 },
            set: { on in var c = irDrafts[sub]; if on { c.flags |= mask } else { c.flags &= ~mask }; irDrafts[sub] = c })) {
            settingLabel(title: title, detail: detail, icon: icon)
        }
        .toggleStyle(.switch)
    }

    // MARK: IR command actions

    private func addIrCommand() {
        guard let sub = firstFreeSub else { return }
        var c = IrCommand()
        let noun = irNouns.first ?? CS_NOUN_USER_VOLUME
        c.noun = UInt8(noun)
        c.action = UInt8(defaultAction(type: CS_TYPE_IR, noun: noun))
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            irDrafts[sub] = defaultIrOperands(for: c)
            expandedSubs.insert(sub)   // open the new button for editing
        }
        subMessages[sub] = nil
    }

    private func removeIrCommand(_ sub: Int) {
        subMessages[sub] = nil
        expandedSubs.remove(sub)
        guard vm.csIrCommands[sub].isConfigured else {
            irDrafts[sub] = IrCommand()   // never applied - drop the draft
            return
        }
        applyingSub = sub
        coordinator.beginCsOperation()
        DispatchQueue.global(qos: .userInitiated).async {
            _ = vm.setCsIrCommand(sub: sub, command: IrCommand())
            DispatchQueue.main.async {
                applyingSub = nil
                coordinator.endCsOperation()
                irDrafts[sub] = vm.csIrCommands[sub]
                subMessages[sub] = nil
            }
        }
    }


    // MARK: IR learn flow (spec §3.6.1)

    private func startLearn(_ sub: Int) {
        learningSub = sub
        coordinator.beginCsOperation()
        learnMessage = "Point the remote at the receiver and press the button to learn."
        subMessages[sub] = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let armed = vm.csIrLearnArm()
            guard armed == .armed else {
                DispatchQueue.main.async {
                    endLearn()
                    learnMessage = nil
                    subMessages[sub] = (armed == .locked
                        ? "\(DeviceLock.lockedMessage) - try again when it has finished."
                        : "No IR receiver is active - apply the receiver first.", true)
                }
                return
            }
            // The learn window is 10 s; poll the result a little past that.
            var result: CsIrLearnResult? = nil
            for _ in 0..<115 {
                Thread.sleep(forTimeInterval: 0.1)
                if let r = vm.csIrLearnRead(), r.state != CS_IR_LEARN_STATE_ARMED {
                    result = r
                    break
                }
            }
            DispatchQueue.main.async { finishLearn(sub, result) }
        }
    }

    private func finishLearn(_ sub: Int, _ result: CsIrLearnResult?) {
        // Ignore a stale completion if the user cancelled or moved on - that
        // path has already released the claim, so don't release it twice.
        guard learningSub == sub else { learnMessage = nil; return }
        endLearn()
        learnMessage = nil
        guard let r = result, r.isDone, r.code != 0 else {
            let timedOut = result?.isTimeout ?? false
            subMessages[sub] = (timedOut ? "No remote button was detected - try again." : "Learn stopped.", timedOut)
            return
        }
        var c = irDrafts[sub]
        c.proto = r.proto
        c.code = r.code
        irDrafts[sub] = c
        subMessages[sub] = ("Learned a \(csIrProtocolName(r.proto)) code. Apply to keep it.", false)
    }

    private func cancelLearn() {
        guard let sub = learningSub else { return }
        endLearn()
        learnMessage = nil
        subMessages[sub] = ("Learn cancelled.", false)
        DispatchQueue.global(qos: .userInitiated).async { vm.csIrLearnCancel() }
    }

    /// Clear the armed learn and release its claim.  Idempotent, so the paths
    /// that race for the same learn - Cancel, a device switch, and the poll
    /// loop's completion - can't double-release it.
    private func endLearn() {
        guard learningSub != nil else { return }
        learningSub = nil
        coordinator.endCsOperation()
        // The device lock taken at arm.  A release never blocks, so it runs
        // here, before any re-arm; idempotent against the read and cancel.
        vm.csIrLearnEnd()
    }

    // MARK: Shared row helpers (mirror the Control Interfaces page)

    @ViewBuilder
    private func settingLabel(title: String, detail: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.body)
                Text(detail)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func settingRow<Control: View>(title: String, detail: String, icon: String,
                                           @ViewBuilder control: () -> Control) -> some View {
        HStack {
            settingLabel(title: title, detail: detail, icon: icon)
            Spacer()
            control()
        }
    }

    /// Names a run of rows inside a card.  A grouped Form already rules a
    /// hairline between its rows, so this needs no divider of its own - an
    /// explicit one lands as a blank row between two of those hairlines, and a
    /// rule drawn after the label just doubles the one below it.  Small caps
    /// alone, delimited by the form's own lines, reads as the band it is.
    @ViewBuilder
    private func groupHeading(_ title: String, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundColor(.secondary)
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Caps-driven model helpers

    private func typeDesc(_ type: Int) -> CsTypeDesc? {
        (type >= 0 && type < vm.csCaps.types.count) ? vm.csCaps.types[type] : nil
    }

    private func nounDesc(_ noun: Int) -> CsNounDesc? {
        (noun >= 0 && noun < vm.csNounDescs.count) ? vm.csNounDescs[noun] : nil
    }

    /// Configurable component types (every type but NONE), from the caps table.
    private var realTypes: [Int] {
        let n = Int(vm.csCaps.typeCount)
        guard n > 1 else { return [] }
        return Array(1..<n)
    }

    /// The slot currently holding the IR receiver (draft or live), if any.  Only
    /// one IR component is allowed per device (spec §1.4 / §4.2).
    private var irReceiverSlot: Int? {
        (0..<slotCount).first {
            Int(drafts[$0].type) == CS_TYPE_IR || Int(vm.csBindings[$0].type) == CS_TYPE_IR
        }
    }

    /// True when `slot` may become an IR receiver: no other slot already is one.
    private func irTypeAvailable(forSlot slot: Int) -> Bool {
        guard let existing = irReceiverSlot else { return true }
        return existing == slot
    }

    /// Types offerable when adding a control: hide IR once a receiver exists,
    /// and the aux outputs, which the Auxiliary Outputs page adds.
    private var addableTypes: [Int] {
        realTypes.filter {
            if isAuxType($0) { return false }
            if $0 == CS_TYPE_IR { return irReceiverSlot == nil }
            if $0 == CS_TYPE_DISPLAY { return displaySlot == nil }
            return true
        }
    }

    /// The slot holding the display component, counting staged drafts so two
    /// cannot be added before either is applied.
    private var displaySlot: Int? {
        (0..<slotCount).first { Int(drafts[$0].type) == CS_TYPE_DISPLAY }
    }

    /// Nouns a given component type can drive (non-empty action intersection).
    private func validNouns(forType type: Int) -> [Int] {
        guard let td = typeDesc(type) else { return [] }
        return (0..<vm.csNounDescs.count).filter { n in
            (vm.csNounDescs[n].actions & td.actions) != 0
        }
    }

    /// One submenu of the Controls picker.
    private struct NounCategory {
        let name: String
        let nouns: [Int]
        /// Name prefixes dropped from an item shown inside this submenu: the
        /// submenu title already says it ("Crossfeed > Preset", not
        /// "Crossfeed > Crossfeed Preset").
        var strip: [String] = []
        /// The family's on/off noun.  Its full name is just the family name, so
        /// inside the submenu it reads "Enable/Disable" instead.
        var enableNoun: Int? = nil
    }

    /// Display grouping for the Controls picker.  Ordered categories, each
    /// listing the nouns it contains; the menu filters these to the ones a
    /// given component type can actually drive.  A noun not named here (a future
    /// firmware's addition) still appears, under "Other".
    private static let nounCategories: [NounCategory] = [
        NounCategory(name: "Volume & Mute",
                     nouns: [CS_NOUN_USER_VOLUME, CS_NOUN_MASTER_VOLUME, CS_NOUN_USER_MUTE]),
        NounCategory(name: "Loudness",
                     nouns: [CS_NOUN_LOUDNESS, CS_NOUN_LOUDNESS_SPL, CS_NOUN_LOUDNESS_INTENSITY],
                     strip: ["Loudness"], enableNoun: CS_NOUN_LOUDNESS),
        NounCategory(name: "Crossfeed",
                     nouns: [CS_NOUN_CROSSFEED, CS_NOUN_CROSSFEED_PRESET, CS_NOUN_CROSSFEED_ITD],
                     strip: ["Crossfeed"], enableNoun: CS_NOUN_CROSSFEED),
        NounCategory(name: "Volume Leveller",
                     nouns: [CS_NOUN_LEVELLER, CS_NOUN_LEVELLER_AMOUNT,
                             CS_NOUN_LEVELLER_SPEED, CS_NOUN_LEVELLER_LOOKAHEAD],
                     strip: ["Leveller"], enableNoun: CS_NOUN_LEVELLER),
        NounCategory(name: "Psychoacoustic Bass",
                     nouns: [CS_NOUN_PSYBASS, CS_NOUN_PSYBASS_CUTOFF, CS_NOUN_PSYBASS_HARMONICS,
                             CS_NOUN_PSYBASS_DRIVE, CS_NOUN_PSYBASS_CHARACTER,
                             CS_NOUN_PSYBASS_ORIGINAL],
                     strip: ["Psych Bass"], enableNoun: CS_NOUN_PSYBASS),
        NounCategory(name: "Subharmonic Synth",
                     nouns: [CS_NOUN_SUBHARM, CS_NOUN_SUBHARM_LOW, CS_NOUN_SUBHARM_HIGH,
                             CS_NOUN_SUBHARM_TOP, CS_NOUN_SUBHARM_BOOST,
                             CS_NOUN_SUBHARM_SELECT, CS_NOUN_SUBHARM_DEPTH,
                             CS_NOUN_SUBHARM_HOLD, CS_NOUN_SUBHARM_CEILING,
                             CS_NOUN_SUBHARM_LINK, CS_NOUN_SUBHARM_SOLO],
                     strip: ["Subharm"], enableNoun: CS_NOUN_SUBHARM),
        NounCategory(name: "Tube Modeller",
                     nouns: [CS_NOUN_TUBE, CS_NOUN_TUBE_TYPE, CS_NOUN_TUBE_DRIVE, CS_NOUN_TUBE_MIX],
                     strip: ["Tube"], enableNoun: CS_NOUN_TUBE),
        NounCategory(name: "Upmixer",
                     nouns: [CS_NOUN_UPMIX, CS_NOUN_UPMIX_CENTER_MODE, CS_NOUN_UPMIX_SURROUND_MODE,
                             CS_NOUN_UPMIX_STRENGTH, CS_NOUN_UPMIX_WIDTH, CS_NOUN_UPMIX_PRESENCE],
                     strip: ["Upmixer"], enableNoun: CS_NOUN_UPMIX),
        NounCategory(name: "Output Limiter",
                     nouns: [CS_NOUN_LIMITER, CS_NOUN_LIMITER_THRESHOLD, CS_NOUN_LIMITER_RELEASE,
                             CS_NOUN_LIMITER_LINK, CS_NOUN_LIMITER_GR],
                     strip: ["Limiter"], enableNoun: CS_NOUN_LIMITER),
        NounCategory(name: "Device",
                     nouns: [CS_NOUN_PRESET, CS_NOUN_PRESET_RELOAD, CS_NOUN_PRESET_SAVE, CS_NOUN_INPUT_SOURCE,
                             CS_NOUN_LG_SYNC, CS_NOUN_OUTPUT_LATENCY]),
        NounCategory(name: "Channels",
                     nouns: [CS_NOUN_PREAMP, CS_NOUN_OUTPUT_GAIN, CS_NOUN_OUTPUT_MUTE,
                             CS_NOUN_OUTPUT_ENABLE, CS_NOUN_OUTPUT_DELAY]),
        NounCategory(name: "Filters",
                     nouns: [CS_NOUN_EQ_BYPASS, CS_NOUN_FILTER_FREQ, CS_NOUN_FILTER_GAIN,
                             CS_NOUN_FILTER_Q, CS_NOUN_FILTER_TYPE, CS_NOUN_FILTER_BYPASS],
                     strip: ["Filter"]),
        NounCategory(name: "Tools", nouns: [CS_NOUN_MACRO, CS_NOUN_SIGGEN,
                                            CS_NOUN_DAC_MUTE_TEST, CS_NOUN_CLIP]),
        NounCategory(name: "Display",
                     nouns: [CS_NOUN_DISPLAY_PAGE, CS_NOUN_PAGE_VALUE, CS_NOUN_DISPLAY_EDIT],
                     strip: ["Display"]),
        NounCategory(name: "Auxiliary Outputs",
                     nouns: [CS_NOUN_AUX, CS_NOUN_AUX_LEVEL],
                     strip: ["Aux"], enableNoun: CS_NOUN_AUX),
        NounCategory(name: "Status",
                     nouns: [CS_NOUN_CPU_LOAD, CS_NOUN_CLIP_CH, CS_NOUN_LEVEL, CS_NOUN_INPUT_LEVEL_MAX,
                             CS_NOUN_SPDIF_LOCK, CS_NOUN_SAMPLE_RATE,
                             CS_NOUN_USB_STREAMING, CS_NOUN_ADAT_ACTIVE, CS_NOUN_LG_PRESENT,
                             CS_NOUN_LG_MUTED]),
    ]

    /// The valid nouns for `type`, bucketed into the display categories above
    /// (empty categories dropped, unknown nouns collected under "Other").  Each
    /// group keeps its category so the menu can shorten its item labels.
    private func nounGroups(forType type: Int) -> [(cat: NounCategory, nouns: [Int])] {
        nounGroups(of: validNouns(forType: type))
    }

    /// `valid` bucketed into the categories, as for `nounGroups(forType:)`.
    private func nounGroups(of valid: [Int]) -> [(cat: NounCategory, nouns: [Int])] {
        let validSet = Set(valid)
        var used = Set<Int>()
        var groups: [(cat: NounCategory, nouns: [Int])] = []
        for cat in Self.nounCategories {
            let ns = cat.nouns.filter { validSet.contains($0) }
            guard !ns.isEmpty else { continue }
            ns.forEach { used.insert($0) }
            groups.append((cat, ns))
        }
        let others = valid.filter { !used.contains($0) }
        if !others.isEmpty { groups.append((NounCategory(name: "Other", nouns: others), others)) }
        return groups
    }

    /// Legal actions for a (type, noun) pair = AND of their two action masks.
    private func validActions(type: Int, noun: Int) -> [Int] {
        guard let td = typeDesc(type), let nd = nounDesc(noun) else { return [] }
        let eff = td.actions & nd.actions
        return (0..<16).filter { (eff & CS_ACT_BIT($0)) != 0 }
    }

    /// A sensible default action for a freshly picked (type, noun).
    private func defaultAction(type: Int, noun: Int) -> Int {
        let avail = validActions(type: type, noun: noun)
        guard !avail.isEmpty else { return 0 }
        let pref: [Int]
        switch type {
        case CS_TYPE_POT:     pref = [CS_ACT_ADJUST]
        case CS_TYPE_ENCODER: pref = [CS_ACT_STEP]
        case CS_TYPE_SWITCH:  pref = [CS_ACT_FOLLOW]
        case CS_TYPE_LED:     pref = [CS_ACT_IND_EQUALS, CS_ACT_IND_ABOVE]
        case CS_TYPE_LED_PWM: pref = [CS_ACT_IND_LEVEL, CS_ACT_IND_ABOVE, CS_ACT_IND_EQUALS]
        // A button and an IR remote command share the same action repertoire.
        case CS_TYPE_BUTTON, CS_TYPE_IR:
                              pref = [CS_ACT_TOGGLE, CS_ACT_TRIGGER, CS_ACT_INC, CS_ACT_SET, CS_ACT_DEC, CS_ACT_MOMENTARY]
        default:              pref = []
        }
        for a in pref where avail.contains(a) { return a }
        return avail.first ?? 0
    }

    /// Build a fresh binding when a slot's component type changes.
    private func makeBinding(type: Int, slot: Int) -> CsBinding {
        if type == CS_TYPE_NONE { return CsBinding() }
        // The IR receiver is a container: it carries only its pin and (optional)
        // INVERT sense; noun/action/operands must all be zero (spec §4.2).  Its
        // remote buttons are separate IrCommand sub-slots, not this binding.
        if type == CS_TYPE_IR {
            var ir = CsBinding()
            ir.type = UInt8(CS_TYPE_IR)
            ir.gpio0 = freePins(slot: slot, type: CS_TYPE_IR).first ?? fallbackPin
            ir.gpio1 = CS_GPIO_UNUSED
            return ir
        }
        // The display is a container too: SDA, SCL, a model in `index` and an
        // address in `value`, every other field 0.  SDA must be an even GPIO
        // and SCL the odd one above it (the pin mux pairs them), so the pins
        // are seeded as a legal pair rather than the next two free numbers.
        if type == CS_TYPE_DISPLAY {
            var disp = CsBinding()
            disp.type = UInt8(CS_TYPE_DISPLAY)
            let pair = freeI2CPair(slot: slot)
            disp.gpio0 = pair.sda
            disp.gpio1 = pair.scl
            disp.index = UInt8(CS_DISP_MODEL_SSD1306_128X64)
            disp.value = 0   // 0 means the model's conventional address
            return disp
        }
        // An aux output is a container too: its pin, and nothing else until
        // the user sets the sense, delays or boot behaviour.  All-zero extras
        // means off at power-on, the safe default for an amplifier trigger.
        if isAuxType(type) {
            var aux = CsBinding()
            aux.type = UInt8(type)
            aux.gpio0 = freePins(slot: slot, type: type).first ?? fallbackPin
            aux.gpio1 = CS_GPIO_UNUSED
            return aux
        }
        var b = CsBinding()
        b.type = UInt8(type)
        let noun = validNouns(forType: type).first ?? CS_NOUN_MASTER_VOLUME
        b.noun = UInt8(noun)
        b.action = UInt8(defaultAction(type: type, noun: noun))
        let twoPin = (typeDesc(type)?.pinCount ?? 1) >= 2
        b.gpio0 = freePins(slot: slot, type: type).first
            ?? csAvail(slot, type)?.validPins().first ?? fallbackPin
        if twoPin {
            b.gpio1 = freePins(slot: slot, type: type, role: 1).first { $0 != b.gpio0 } ?? (b.gpio0 == 0 ? 1 : 0)
        } else {
            b.gpio1 = CS_GPIO_UNUSED
        }
        return defaultOperands(for: b)
    }

    /// Reset value/step/range to sensible defaults for the binding's action+kind.
    /// Leaves `target`/`index` alone (they persist across action edits; the noun
    /// picker resets them when the addressing changes).
    private func defaultOperands(for binding: CsBinding) -> CsBinding {
        var b = binding
        let nd = nounDesc(Int(b.noun))
        let action = Int(b.action)
        let kind = nd?.kind ?? CS_KIND_BOOL
        let unit = nd?.unit ?? CS_UNIT_DB
        b.value = 0; b.step = 0; b.rangeMin = 0; b.rangeMax = 0
        // The delays survive an edit that keeps the binding an LED following a
        // boolean condition (only the comparand changed); anywhere else they
        // must go back to zero or the device rejects the whole binding.
        if !csDelaysAllowed(type: Int(b.type), action: action) {
            b.onDelay = 0; b.offDelay = 0
        }
        switch action {
        case CS_ACT_STEP, CS_ACT_INC, CS_ACT_DEC:
            // Continuous: step 0 = the firmware unit default (1 dB / 1 % / 1/12
            // octave).  Enum: one position per detent/press.
            if kind == CS_KIND_ENUM { b.step = 1 }
        case CS_ACT_SET, CS_ACT_MOMENTARY:
            if kind == CS_KIND_CONTINUOUS { b.value = nd?.maxQ8 ?? 0 }
            else if kind == CS_KIND_BOOL { b.value = 1 }
        case CS_ACT_IND_EQUALS:
            if kind == CS_KIND_BOOL { b.value = 1 }
        case CS_ACT_IND_ABOVE:
            // Default the LED threshold to a quarter of the way up the range
            // (e.g. -45 dB on a -60..0 level meter).
            if kind == CS_KIND_CONTINUOUS {
                let lo = csDecodeValue(nd?.minQ8 ?? 0, unit: unit)
                let hi = csDecodeValue(nd?.maxQ8 ?? 0, unit: unit)
                b.value = csEncodeValue(lo + 0.25 * (hi - lo), unit: unit)
            }
        default:
            break   // IND_LEVEL / ADJUST use the full range (0,0)
        }
        // PAGE_VALUE resolves its item at event time, so it has no static
        // operands to carry; the firmware rejects the binding if any is set.
        // It reads as a 1-value enum, which would otherwise pick up a step of 1.
        if Int(b.noun) == CS_NOUN_PAGE_VALUE {
            b.value = 0; b.step = 0; b.rangeMin = 0; b.rangeMax = 0
        }
        return sanitizeGroupFlags(b)
    }

    /// Bring the caps v9 group flags back into the set the firmware accepts
    /// after a noun or action edit (groups+macros spec §6).  The whole binding
    /// is rejected if any of the three bits is set where it does not belong, so
    /// a stale bit left over from a previous noun would break Apply with a
    /// message that points at nothing the user can see.
    private func sanitizeGroupFlags(_ binding: CsBinding) -> CsBinding {
        var b = binding
        guard b.flags & CS_FLAG_GROUP != 0 else {
            b.flags &= ~(CS_FLAG_LINK_ABS | CS_FLAG_GROUP_ALL)
            return b
        }
        let noun = Int(b.noun)
        let action = Int(b.action)
        // Grouping needs a targeted noun with a group of the right channel
        // space behind it, and never applies to a trigger.
        let usable = compatibleGroups(forNoun: noun)
        if usable.isEmpty || action == CS_ACT_TRIGGER {
            b.flags &= ~(CS_FLAG_GROUP | CS_FLAG_LINK_ABS | CS_FLAG_GROUP_ALL)
            b.target = 0
            return b
        }
        if !usable.contains(Int(b.target)) { b.target = UInt8(usable[0]) }
        let kind = nounDesc(noun)?.kind ?? CS_KIND_BOOL
        if !(action == CS_ACT_ADJUST && kind == CS_KIND_CONTINUOUS) {
            b.flags &= ~CS_FLAG_LINK_ABS
        }
        if !(action == CS_ACT_IND_EQUALS || action == CS_ACT_IND_ABOVE) {
            b.flags &= ~CS_FLAG_GROUP_ALL
        }
        return b
    }

    // MARK: Display wiring, config and pages (caps v10)

    /// The panel's identity and wiring.  SCL is not offered separately: the pin
    /// mux fixes it as SDA + 1, so showing it as a second picker would only let
    /// the user build a pair the device rejects.
    @ViewBuilder
    private func displayWiringRows(_ slot: Int) -> some View {
        let b = drafts[slot]
        groupHeading("Wiring")
        settingRow(title: "Model", detail: "The type of display connected.", icon: "display") {
            Picker("", selection: Binding(
                get: { Int(drafts[slot].index) },
                set: { newModel in
                    var nb = drafts[slot]
                    nb.index = UInt8(newModel)
                    // The address is stored as 0 = "the model's usual address",
                    // so a model change carries that convention with it rather
                    // than stranding the previous model's default.
                    if nb.value != 0, UInt8(truncatingIfNeeded: nb.value) == csDisplayDefaultAddress(Int(drafts[slot].index)) {
                        nb.value = 0
                    }
                    drafts[slot] = nb
                })) {
                ForEach(Array(1..<max(2, min(Int(vm.csDisplayModelCount), CS_DISP_MODEL_COUNT))), id: \.self) { m in
                    Text(csDisplayModelName(m)).tag(m)
                }
            }
            .labelsHidden()
            .fixedSize()
        }

        csDisplayPinRow(slot, title: "SDA Pin", detail: "Serial data line.", icon: "arrow.left.arrow.right", role: 0)
        csDisplayPinRow(slot, title: "SCL Pin", detail: "Serial clock line, on the same I2C bus as SDA.",
                        icon: "clock", role: 1)

        settingRow(title: "Address",
                   detail: "7-bit I2C address. Default is the model's usual one (0x\(String(csDisplayDefaultAddress(Int(b.index)), radix: 16, uppercase: true))).",
                   icon: "number") {
            Picker("", selection: Binding(
                get: { Int(drafts[slot].value) },
                set: { var nb = drafts[slot]; nb.value = Int16($0); drafts[slot] = nb })) {
                Text("Default").tag(0)
                ForEach([0x27, 0x3C, 0x3D, 0x3E, 0x3F], id: \.self) { addr in
                    Text("0x" + String(addr, radix: 16, uppercase: true)).tag(addr)
                }
            }
            .labelsHidden()
            .fixedSize()
        }

        displayStatusRow()
    }

    /// The last live edit the device refused.  The config and page rows apply
    /// as they are edited, so there is no Apply button to carry the reason.
    @ViewBuilder
    private func displayRejectionRow() -> some View {
        let status = vm.csDisplayLastStatus
        if status != PIN_CONFIG_SUCCESS {
            let msg = statusMessage(status)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange).font(.caption)
                Text(msg.message).font(.caption2).foregroundColor(.orange)
            }
        }
    }

    /// Live panel state.  A miswired or absent module announces itself through
    /// the I2C abort counter: the driver keeps retrying, so the count climbs
    /// rather than the feature failing silently.
    @ViewBuilder
    private func displayStatusRow() -> some View {
        let st = vm.csDisplayStatus
        let (text, colour): (String, Color) = {
            switch st.initState {
            case CS_DISP_STATE_LIVE:  return ("Running", .green)
            case CS_DISP_STATE_INIT:  return ("Starting up", .secondary)
            case CS_DISP_STATE_ERROR: return ("Not responding", .orange)
            default:                  return ("Not started", .secondary)
            }
        }()
        HStack(spacing: 8) {
            settingLabel(title: "Panel State",
                         detail: st.nakCount > 0
                             ? "\(st.nakCount) I2C error\(st.nakCount == 1 ? "" : "s") so far. Check wiring, pull-up resistors, and the address."
                             : "Reported by the device.",
                         icon: "waveform.path.ecg")
            Spacer()
            Text(text).font(.caption).foregroundColor(colour)
        }
    }

    /// How the panel chooses what to show when nothing has just changed.
    @ViewBuilder
    private func displayConfigRows() -> some View {
        let cfg = vm.csDisplayCfg
        groupHeading("Behavior")

        settingRow(title: "Idle Behavior", detail: "What the panel rests on between changes.", icon: "rectangle.on.rectangle") {
            Picker("", selection: displayCfgBinding(\.mode)) {
                Text("One page").tag(CS_DMODE_FIXED)
                Text("Cycle Dashboard").tag(CS_DMODE_CYCLE_SELECTED)
                Text("Cycle All").tag(CS_DMODE_CYCLE_ALL)
            }
            .labelsHidden()
            .fixedSize()
        }

        if cfg.mode == CS_DMODE_FIXED {
            settingRow(title: "Page", detail: "Which page rests on screen.", icon: "doc.text") {
                Picker("", selection: displayCfgBinding(\.homePage)) {
                    ForEach(Array(0..<UInt8(vm.csDisplayPageCount)), id: \.self) { i in
                        Text(displayPageMenuLabel(Int(i))).tag(i)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        } else {
            displaySecondsRow(title: "Cycle Every",
                              detail: "How long each page stays up.",
                              icon: "clock.arrow.circlepath",
                              keyPath: \.dwell, minimum: CS_DISPLAY_MIN_DWELL)
        }

        displaySecondsRow(title: "Pop-Up Hold",
                          detail: "Duration for which a change remains on-screen. Zero turns pop-ups off.",
                          icon: "bell.badge",
                          keyPath: \.overlayHold, minimum: 0)

        if cfg.overlayHold > 0 {
            displayFlagToggle(CS_DCFG_OVERLAY_ANY,
                              title: "All Changes Pop-Up",
                              detail: "Show changes made by a knob, button or remote key even if the parameter doesn't correspond to a dashboard page.",
                              icon: "sparkles")
        }

        groupHeading("Editing")

        displaySecondsRow(title: "Editing Times Out",
                          detail: "Disarm editing after this long untouched. Zero leaves it armed until switched off.",
                          icon: "hourglass",
                          keyPath: \.editTimeout, minimum: 0)

        displayFlagToggle(CS_DCFG_EDIT_GATED,
                          title: "Arm Before Editing",
                          detail: "When enabled, an encoder or button browses pages unless Allow Editing is toggled. When disabled, an encoder or button will always adjust the displayed value.",
                          icon: "lock")

        // Gated with nothing able to arm it is a dead end the device cannot
        // refuse: both halves are valid on their own, and the control just
        // browses forever.  Only says so once a control actually depends on it.
        if displayEditingUnreachable {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange).font(.caption)
                Text("Nothing can arm editing, so a Browse/Adjust control can only browse pages. Bind a button or remote key to Allow Editing.")
                    .font(.caption2).foregroundColor(.orange)
            }
        }

        groupHeading("Appearance")

        settingRow(title: "Brightness",
                   detail: "OLED contrast, applied when the panel next starts. Zero is the driver default.",
                   icon: "sun.max") {
            ValueField(label: "", value: Float(vm.csDisplayCfg.brightness), width: 44,
                       scrollStep: 8, minValue: 0, maxDecimals: 0, labelWidth: 0) { v in
                var cfg = vm.csDisplayCfg
                cfg.brightness = UInt8(min(255, max(0, v.rounded())))
                vm.csDisplayCfg = cfg
                applyDisplayCfg(cfg)
            }
        }

        // Per-line alignment (caps v11).  Both lines are placed across the
        // panel's full width, whichever view is up: pages, the pop-up, the
        // cycle-everything rotation and the idle line all follow these.
        if vm.csDisplayAlignSupported {
            displayAlignRow(title: "Name Alignment",
                            detail: "Horizontal placement of the current page's name.",
                            icon: "textformat", keyPath: \.labelAlign)
            displayAlignRow(title: "Value Alignment",
                            detail: "Horizontal placement of the current page's value.",
                            icon: "number", keyPath: \.valueAlign)
        }
    }

    /// One line's horizontal alignment.  The two 2-bit fields live in the
    /// config's flags byte, so `CsDisplayCfg` exposes them as properties and
    /// the ordinary config binding drives them.
    @ViewBuilder
    private func displayAlignRow(title: String, detail: String, icon: String,
                                 keyPath: WritableKeyPath<CsDisplayCfg, UInt8>) -> some View {
        settingRow(title: title, detail: detail, icon: icon) {
            Picker("", selection: displayCfgBinding(keyPath)) {
                Text("Left").tag(CS_DALIGN_LEFT)
                Text("Centre").tag(CS_DALIGN_CENTRE)
                Text("Right").tag(CS_DALIGN_RIGHT)
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    /// A 0.1 s-unit config field, entered in whole seconds.
    @ViewBuilder
    private func displaySecondsRow(title: String, detail: String, icon: String,
                                   keyPath: WritableKeyPath<CsDisplayCfg, UInt16>,
                                   minimum: UInt16) -> some View {
        settingRow(title: title, detail: detail, icon: icon) {
            ValueField(label: "s", value: Float(vm.csDisplayCfg[keyPath: keyPath]) / 10,
                       width: 44, scrollStep: 1, minValue: 0, maxDecimals: 1) { v in
                var cfg = vm.csDisplayCfg
                let tenths = UInt16(min(6553, max(0, (v * 10).rounded())))
                // The firmware refuses a dwell under its floor, so snap rather
                // than let Apply fail on a value the field allowed.
                cfg[keyPath: keyPath] = (tenths == 0 && minimum == 0) ? 0 : max(minimum, tenths)
                vm.csDisplayCfg = cfg
                applyDisplayCfg(cfg)
            }
        }
    }

    @ViewBuilder
    private func displayFlagToggle(_ mask: UInt8, title: String, detail: String, icon: String) -> some View {
        Toggle(isOn: Binding(
            get: { vm.csDisplayCfg.flags & mask != 0 },
            set: { on in
                var cfg = vm.csDisplayCfg
                if on { cfg.flags |= mask } else { cfg.flags &= ~mask }
                vm.csDisplayCfg = cfg
                applyDisplayCfg(cfg)
            })) {
            settingLabel(title: title, detail: detail, icon: icon)
        }
        .toggleStyle(.switch)
    }

    private func displayCfgBinding<V: Equatable>(_ keyPath: WritableKeyPath<CsDisplayCfg, V>) -> Binding<V> {
        Binding(
            get: { vm.csDisplayCfg[keyPath: keyPath] },
            set: { newValue in
                var cfg = vm.csDisplayCfg
                cfg[keyPath: keyPath] = newValue
                // A cycle mode has a dwell floor; entering one from FIXED with
                // an unset dwell would otherwise be rejected on apply.
                if cfg.mode != CS_DMODE_FIXED { cfg.dwell = max(CS_DISPLAY_MIN_DWELL, cfg.dwell) }
                vm.csDisplayCfg = cfg
                applyDisplayCfg(cfg)
            })
    }

    /// The display config applies immediately rather than staging behind Apply:
    /// it is one small record with no dependent edits, and the panel shows the
    /// result the moment it lands.  Save/Revert still governs whether it sticks.
    ///
    /// A ValueField commits on each scroll detent, so this can fire many times
    /// a second.  The view model coalesces the writes onto its serial queue:
    /// dispatching each to a global queue instead parked a thread per edit on
    /// that same serial queue, and ran a full deferred round trip for values
    /// the user had already scrolled past.
    private func applyDisplayCfg(_ cfg: CsDisplayCfg) {
        vm.queueDisplayCfg(cfg)
    }

    // MARK: Display pages

    private var visibleDisplayPages: [Int] {
        (0..<vm.csDisplayPageCount).filter { vm.csDisplayPages[$0].isActive }
    }

    private var firstFreeDisplayPage: Int? {
        (0..<vm.csDisplayPageCount).first { !vm.csDisplayPages[$0].isActive }
    }

    /// Nouns a page can show: anything the platform has, minus the three
    /// display nouns themselves, which the firmware rejects as page nouns
    /// (a page showing which page is shown says nothing).
    ///
    /// MACRO stays: the spec only skips it in the cycle-everything rotation,
    /// not as an explicit page, and its live read is the running macro - worth
    /// a page on a panel that fires them.
    private func displayPageNouns() -> [Int] {
        (0..<vm.csNounDescs.count).filter { n in
            vm.csNounDescs[n].actions != 0
                && n != CS_NOUN_DISPLAY_PAGE && n != CS_NOUN_DISPLAY_EDIT
                && n != CS_NOUN_PAGE_VALUE
        }
    }

    private func displayPageMenuLabel(_ index: Int) -> String {
        guard vm.csDisplayPages.indices.contains(index) else { return "Page \(index + 1)" }
        let page = vm.csDisplayPages[index]
        guard page.isActive else { return "Page \(index + 1) (empty)" }
        return "\(index + 1). \(displayPageSummary(page))"
    }

    /// "Out 3 Gain" - the label the panel itself renders.
    private func displayPageSummary(_ page: CsDisplayPage) -> String {
        let noun = nounName(Int(page.noun), forType: CS_TYPE_NONE)
        guard let nd = nounDesc(Int(page.noun)), nd.isTargeted else { return noun }
        let where_ = page.isGrouped
            ? vm.csGroupName(Int(page.target))
            : targetName(nd, Int(page.target))
        if nd.hasBand { return "\(where_) \(bandName(Int(page.index))) \(noun)" }
        return "\(where_) \(noun)"
    }

    /// Column widths for the page table, shared by the header and every row so
    /// the checkboxes line up under their titles.
    private static let pageNumberWidth: CGFloat = 18
    private static let pageOptionWidth: CGFloat = 40
    private static let pageRemoveWidth: CGFloat = 16

    /// Large text is a graphic-OLED feature; character modules ignore it.
    private var displayIsGraphic: Bool {
        vm.csDisplaySlot.map { csDisplayIsGraphic(Int(vm.csBindings[$0].index)) } ?? false
    }

    @ViewBuilder
    private func displayPagesSection() -> some View {
        groupHeading("Dashboard Pages")

        if !visibleDisplayPages.isEmpty {
            displayPageHeader()
        }

        ForEach(visibleDisplayPages, id: \.self) { i in
            displayPageRow(i)
        }

        HStack {
            Button {
                guard let i = firstFreeDisplayPage else { return }
                var page = CsDisplayPage()
                page.noun = UInt8(displayPageNouns().first ?? CS_NOUN_USER_VOLUME)
                page.flags = CS_DPAGE_ACTIVE
                applyDisplayPage(i, page)
            } label: {
                Label("Add Page", systemImage: "plus")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .fixedSize()
            .disabled(firstFreeDisplayPage == nil || !vm.isDeviceConnected)
            Spacer()
            if firstFreeDisplayPage == nil {
                Text("All \(vm.csDisplayPageCount) page slots are in use.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    /// Titles over the option columns, so each row needs only bare checkboxes.
    private func displayPageHeader() -> some View {
        HStack(spacing: 8) {
            Spacer().frame(width: Self.pageNumberWidth)
            Text("Shows")
            Spacer()
            if displayIsGraphic {
                Text("Large").frame(width: Self.pageOptionWidth)
            }
            if vm.csDisplayBarSupported {
                Text("Bar").frame(width: Self.pageOptionWidth)
            }
            Spacer().frame(width: Self.pageRemoveWidth)
        }
        .font(.caption)
        .foregroundColor(.secondary)
    }

    /// One page on one line: what it shows and for which channel or band, then
    /// its options in the header's columns.  A row whose pickers are too wide
    /// for one line moves the channel and band under the parameter instead.
    /// Applies on change like the config does.
    private func displayPageRow(_ i: Int) -> some View {
        let page = vm.csDisplayPages[i]
        let shown = vm.csDisplayStatus.currentPage == UInt8(i)
        return HStack(spacing: 8) {
            // The page on screen now is picked out in the number column rather
            // than with a marker of its own, so no column sits empty.
            Text("\(i + 1)")
                .font(.callout.monospacedDigit().weight(shown ? .bold : .regular))
                .foregroundColor(shown ? .accentColor : .secondary)
                .frame(width: Self.pageNumberWidth, alignment: .trailing)
                .help(shown ? "On the display now" : "")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    displayPageNounMenu(i)
                    displayPageTargetPickers(i)
                }
                VStack(alignment: .leading, spacing: 4) {
                    displayPageNounMenu(i)
                    HStack(spacing: 8) { displayPageTargetPickers(i) }
                }
            }

            Spacer(minLength: 8)

            if displayIsGraphic {
                Toggle("Large value", isOn: Binding(
                    get: { vm.csDisplayPages[i].isLarge },
                    set: { on in
                        var p = vm.csDisplayPages[i]
                        if on { p.flags |= CS_DPAGE_LARGE } else { p.flags &= ~CS_DPAGE_LARGE }
                        applyDisplayPage(i, p)
                    }))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .frame(width: Self.pageOptionWidth)
                    .help("Draw the value in large text.")
            }
            if vm.csDisplayBarSupported {
                // Greyed rather than hidden on a noun that cannot carry a bar,
                // so the column stays whole and the tooltip says why.
                let barAllowed = displayPageBarAllowed(Int(page.noun))
                Toggle("Level bar", isOn: Binding(
                    get: { vm.csDisplayPages[i].hasBar },
                    set: { on in
                        var p = vm.csDisplayPages[i]
                        if on { p.flags |= CS_DPAGE_BAR } else { p.flags &= ~CS_DPAGE_BAR }
                        applyDisplayPage(i, p)
                    }))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(!barAllowed)
                    .frame(width: Self.pageOptionWidth)
                    .help(barAllowed ? displayBarHelp(isGraphic: displayIsGraphic)
                                     : "Only a value with a range can be drawn as a bar.")
            }
            Button(role: .destructive) {
                applyDisplayPage(i, CsDisplayPage())
            } label: {
                Image(systemName: "minus.circle").font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundColor(.secondary)
            .frame(width: Self.pageRemoveWidth)
            .help("Remove this page")
        }
        .padding(.vertical, 2)
    }

    /// The page's parameter, grouped into the same submenus as the Controls picker.
    private func displayPageNounMenu(_ i: Int) -> some View {
        let groups = nounGroups(of: displayPageNouns())
        let current = Int(vm.csDisplayPages[i].noun)
        return Menu {
            if groups.count <= 1 {
                ForEach(groups.first?.nouns ?? [], id: \.self) { n in
                    displayPageNounItem(i, n, current: current, in: nil)
                }
            } else {
                ForEach(groups, id: \.cat.name) { group in
                    Menu(group.cat.name) {
                        ForEach(group.nouns, id: \.self) { n in
                            displayPageNounItem(i, n, current: current, in: group.cat)
                        }
                    }
                }
            }
        } label: {
            // Page rows share a line with the channel and band pickers.
            Text(nounName(current, forType: CS_TYPE_NONE)
                .replacingOccurrences(of: "Frequency", with: "Freq"))
        }
        .menuStyle(.button)
        .fixedSize()
    }

    /// The channel or group, and the band for a filter parameter; nothing for
    /// a parameter with no target.
    @ViewBuilder
    private func displayPageTargetPickers(_ i: Int) -> some View {
        let page = vm.csDisplayPages[i]
        if let nd = nounDesc(Int(page.noun)), nd.isTargeted {
            Picker("", selection: Binding<CsTargetChoice>(
                get: {
                    let p = vm.csDisplayPages[i]
                    return p.isGrouped ? .group(Int(p.target)) : .channel(Int(p.target))
                },
                set: { choice in
                    var p = vm.csDisplayPages[i]
                    switch choice {
                    case .channel(let c): p.flags &= ~CS_DPAGE_GROUP; p.target = UInt8(c)
                    case .group(let g):   p.flags |= CS_DPAGE_GROUP;  p.target = UInt8(g)
                    }
                    // The new channel or group may not offer the band.
                    if nd.hasBand {
                        let opts = bandOptions(noun: Int(p.noun), target: Int(p.target), grouped: p.isGrouped)
                        if !opts.contains(Int(p.index)) { p.index = UInt8(opts.first ?? 0) }
                    }
                    applyDisplayPage(i, p)
                })) {
                Section(targetNounPlural(nd)) {
                    ForEach(targetChoices(nd, noun: Int(page.noun)), id: \.self) { t in
                        Text(targetName(nd, t)).tag(CsTargetChoice.channel(t))
                    }
                }
                let usable = compatibleGroups(forNoun: Int(page.noun))
                if !usable.isEmpty {
                    Section("Groups") {
                        ForEach(usable, id: \.self) { g in
                            Text(groupMenuLabel(g)).tag(CsTargetChoice.group(g))
                        }
                    }
                }
            }
            .labelsHidden()
            .fixedSize()

            if nd.hasBand {
                Picker("", selection: Binding(
                    get: { Int(vm.csDisplayPages[i].index) },
                    set: { band in
                        var p = vm.csDisplayPages[i]
                        p.index = UInt8(band)
                        applyDisplayPage(i, p)
                    })) {
                    ForEach(bandOptions(noun: Int(page.noun), target: Int(page.target),
                                        grouped: page.isGrouped), id: \.self) { band in
                        Text(bandName(band)).tag(band)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    /// One item of a page's noun menu, check-marked when it's the page's noun.
    private func displayPageNounItem(_ i: Int, _ noun: Int, current: Int, in cat: NounCategory?) -> some View {
        let label = nounMenuLabel(noun, forType: CS_TYPE_NONE, in: cat)
        return Button { setDisplayPageNoun(i, noun) } label: {
            if noun == current {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }

    private func setDisplayPageNoun(_ i: Int, _ newNoun: Int) {
        guard newNoun != Int(vm.csDisplayPages[i].noun) else { return }
        var p = vm.csDisplayPages[i]
        p.noun = UInt8(newNoun)
        p.target = 0; p.index = 0
        p.flags &= ~CS_DPAGE_GROUP
        // A bar needs a range to plot inside; switching to a switch or a mode
        // leaves it with none, and the device rejects the whole page rather than
        // ignoring the flag.
        if !displayPageBarAllowed(newNoun) { p.flags &= ~CS_DPAGE_BAR }
        applyDisplayPage(i, p)
    }

    /// Whether a page may carry a level bar (caps v13, display spec §5.2).  The
    /// bar plots the value inside the noun's own range, so it needs one: the
    /// firmware refuses the flag on every switch and mode, and on any continuous
    /// noun whose range is empty.
    private func displayPageBarAllowed(_ noun: Int) -> Bool {
        guard vm.csDisplayBarSupported, let nd = nounDesc(noun),
              nd.kind == CS_KIND_CONTINUOUS else { return false }
        return csDecodeValue(nd.maxQ8, unit: nd.unit) > csDecodeValue(nd.minQ8, unit: nd.unit)
    }

    /// Where the bar ends up, which is worth saying: on a two-row character
    /// panel it costs the value its own row, and the name shortens to make room.
    private func displayBarHelp(isGraphic: Bool) -> String {
        if isGraphic { return "Fills the value's own row behind the text, with no row given up." }
        guard let slot = vm.csDisplaySlot else { return "Draws a bar for the value." }
        let model = Int(vm.csBindings[slot].index)
        return model == CS_DISP_MODEL_LCD2004 || model == CS_DISP_MODEL_CHAR_OLED_20X4
            ? "Draws the bar on the bottom row."
            : "Draws the bar on the bottom row, moving the value up beside its name."
    }

    private func applyDisplayPage(_ index: Int, _ page: CsDisplayPage) {
        vm.csDisplayPages[index] = page
        vm.queueDisplayPage(index, page)
    }

    // MARK: Pin answers
    //
    // Every pin rule (mux pairs, ADC pins, PWM slices, button sharing, the I2C
    // bus the control interface holds) is the device's: the rows come from
    // CS.BINDING_PIN_AVAIL for the slot and type.

    private func csAvail(_ slot: Int, _ type: Int) -> PinAvailability? {
        vm.pinMap.snapshot.cs[CsAvailKey(slot: slot, type: type)]
    }

    /// A pin to seed with when the device has not answered yet.
    private var fallbackPin: UInt8 { vm.pinMap.snapshot.state?.gpios.first ?? 0 }

    /// Free pins for a new binding of `type` in `slot`, in pin order.
    private func freePins(slot: Int, type: Int, role: Int = 0) -> [UInt8] {
        csAvail(slot, type)?.freePins(role: role) ?? []
    }

    /// The first free SDA/SCL pair on one I2C bus.
    private func freeI2CPair(slot: Int) -> (sda: UInt8, scl: UInt8) {
        if let a = csAvail(slot, CS_TYPE_DISPLAY) {
            for g in 0..<a.groupCount {
                if let sda = a.freePins(role: 0, group: g).first, let scl = a.freePins(role: 1, group: g).first {
                    return (sda, scl)
                }
            }
        }
        return (fallbackPin, fallbackPin &+ 1)
    }

    /// One display bus pin.  Picking a pin on the other bus moves its partner there.
    private func csDisplayPinRow(_ slot: Int, title: String, detail: String, icon: String, role: Int) -> some View {
        let avail = csAvail(slot, CS_TYPE_DISPLAY)
        let current = role == 0 ? drafts[slot].gpio0 : drafts[slot].gpio1
        return settingRow(title: title, detail: detail, icon: icon) {
            PinPopUpButton(choices: vm.pinChoices(avail, mode: .claim, function: .controlSurface, index: slot,
                                                  role: role, current: current),
                           selection: current,
                           enabled: vm.pinEditUnavailableReason(.controlSurface) == nil) { pin in
                var nb = drafts[slot]
                if role == 0 { nb.gpio0 = pin } else { nb.gpio1 = pin }
                if let avail, let group = avail.group(of: pin, role: role) {
                    let partner = role == 0 ? nb.gpio1 : nb.gpio0
                    if avail.group(of: partner, role: 1 - role) != group,
                       let seat = avail.freePins(role: 1 - role, group: group).first {
                        if role == 0 { nb.gpio1 = seat } else { nb.gpio0 = seat }
                    }
                }
                drafts[slot] = nb
            }
            .help(vm.pinEditUnavailableReason(.controlSurface) ?? "")
            .frame(width: 92)
        }
    }

    /// The address the panel actually answers on: the model default when the
    /// binding stores 0.
    private func displayAddress(_ b: CsBinding) -> UInt8 {
        b.value == 0 ? csDisplayDefaultAddress(Int(b.index)) : UInt8(truncatingIfNeeded: b.value)
    }

    /// Pin rows for one role of a binding: the device's answer for this slot
    /// and type, with the sibling encoder pin left out so the two channels
    /// cannot collide.  A button may also share a pin other buttons hold.
    private func pinCandidates(slot: Int, type: Int, isSecond: Bool) -> [PinChoice] {
        let twoPin = (typeDesc(type)?.pinCount ?? 1) >= 2
        let sibling: UInt8? = twoPin ? (isSecond ? drafts[slot].gpio0 : drafts[slot].gpio1) : nil
        let current = isSecond ? drafts[slot].gpio1 : drafts[slot].gpio0
        let avail = csAvail(slot, type)
        return vm.pinChoices(avail, mode: .claim, function: .controlSurface, index: slot,
                             role: isSecond ? 1 : 0, current: current == CS_GPIO_UNUSED ? nil : current,
                             extraFree: type == CS_TYPE_BUTTON ? (avail?.shareable ?? 0) : 0)
            .filter { $0.pin != sibling }
    }

    // MARK: Bindings that re-default on structural changes

    private func typeBinding(_ slot: Int) -> Binding<Int> {
        Binding(
            get: { Int(drafts[slot].type) },
            set: { newType in
                if newType != Int(drafts[slot].type) {
                    drafts[slot] = makeBinding(type: newType, slot: slot)
                }
            })
    }

    private func nounBinding(_ slot: Int) -> Binding<Int> {
        Binding(
            get: { Int(drafts[slot].noun) },
            set: { newNoun in
                guard newNoun != Int(drafts[slot].noun) else { return }
                var b = drafts[slot]
                b.noun = UInt8(newNoun)
                // Reset the channel/band address; the new noun may address
                // differently (or not at all).
                b.target = 0
                b.index = 0
                let acts = validActions(type: Int(b.type), noun: newNoun)
                if !acts.contains(Int(b.action)) {
                    b.action = UInt8(defaultAction(type: Int(b.type), noun: newNoun))
                }
                drafts[slot] = defaultOperands(for: b)
            })
    }

    private func actionBinding(_ slot: Int) -> Binding<Int> {
        Binding(
            get: { Int(drafts[slot].action) },
            set: { newAction in
                guard newAction != Int(drafts[slot].action) else { return }
                var b = drafts[slot]
                b.action = UInt8(newAction)
                drafts[slot] = defaultOperands(for: b)
            })
    }

    // MARK: Display labels

    private func typeName(_ type: Int) -> String {
        switch type {
        case CS_TYPE_NONE:    return "None"
        case CS_TYPE_BUTTON:  return "Push Button"
        case CS_TYPE_SWITCH:  return "Toggle Switch"
        case CS_TYPE_POT:     return "Potentiometer / Fader"
        case CS_TYPE_ENCODER: return "Rotary Encoder"
        case CS_TYPE_LED:     return "Indicator LED"
        case CS_TYPE_LED_PWM: return "Dimmable LED"
        case CS_TYPE_IR:      return "IR Remote"
        case CS_TYPE_DISPLAY: return "Display"
        case CS_TYPE_AUX_OUT: return "On/Off Output"
        case CS_TYPE_AUX_PWM: return "Dimmable Output"
        default:              return "Type \(type)"
        }
    }

    private func typeIcon(_ type: Int) -> String {
        switch type {
        case CS_TYPE_BUTTON:  return "hand.tap"
        case CS_TYPE_SWITCH:  return "switch.2"
        case CS_TYPE_POT:     return "dial.medium"
        case CS_TYPE_ENCODER: return "dial.high"
        case CS_TYPE_LED:     return "lightbulb.fill"
        case CS_TYPE_LED_PWM: return "sun.max.fill"
        case CS_TYPE_IR:      return "av.remote"
        case CS_TYPE_DISPLAY: return "display"
        case CS_TYPE_AUX_OUT: return "power"
        case CS_TYPE_AUX_PWM: return "sun.max"
        default:              return "dial.medium"
        }
    }

    /// Badge tint per component type.  Cool hues matching the settings sidebar
    /// palette, with warm hues reserved for the LEDs (they are, after all, lights).
    private func typeTint(_ type: Int) -> Color {
        switch type {
        case CS_TYPE_BUTTON:  return Color(red: 0.20, green: 0.62, blue: 0.74)  // cyan
        case CS_TYPE_SWITCH:  return Color(red: 0.15, green: 0.49, blue: 0.62)  // deep teal
        case CS_TYPE_POT:     return Color(red: 0.21, green: 0.49, blue: 0.82)  // blue
        case CS_TYPE_ENCODER: return Color(red: 0.34, green: 0.37, blue: 0.80)  // indigo
        case CS_TYPE_LED:     return Color(red: 0.93, green: 0.63, blue: 0.18)  // amber
        case CS_TYPE_LED_PWM: return Color(red: 0.90, green: 0.45, blue: 0.20)  // warm orange
        case CS_TYPE_IR:      return Color(red: 0.55, green: 0.35, blue: 0.72)  // violet
        case CS_TYPE_DISPLAY: return Color(red: 0.016, green: 0.522, blue: 0.435) // teal
        case CS_TYPE_AUX_OUT: return Color(red: 0.478, green: 0.353, blue: 0.675) // purple, as the sidebar
        case CS_TYPE_AUX_PWM: return Color(red: 0.62, green: 0.40, blue: 0.62)  // mauve
        default:              return Color(red: 0.46, green: 0.53, blue: 0.62)  // slate
        }
    }

    /// True when this component only shows state (LED or PWM LED).
    private func isIndicatorType(_ type: Int) -> Bool {
        type == CS_TYPE_LED || type == CS_TYPE_LED_PWM
    }

    /// Label for one item of the Controls menu.  Inside a submenu the category
    /// title carries the family, so the item drops the repeated prefix and the
    /// family's on/off noun reads "Enable/Disable".  `cat` is nil when the menu
    /// is flat (a single category), where the full name is what's wanted, as it
    /// is everywhere else a noun stands alone (the menu's own label, summaries).
    private func nounMenuLabel(_ noun: Int, forType type: Int, in cat: NounCategory?) -> String {
        let full = nounName(noun, forType: type)
        guard let cat else { return full }
        if noun == cat.enableNoun {
            // An indicator or a display page (CS_TYPE_NONE) shows the state
            // rather than changing it.
            return isIndicatorType(type) || type == CS_TYPE_NONE ? "Enabled" : "Enable/Disable"
        }
        for p in cat.strip where full.hasPrefix(p + " ") {
            return String(full.dropFirst(p.count + 1))
        }
        return full
    }

    private func nounName(_ noun: Int, forType type: Int) -> String {
        // A few nouns read differently as an indicator vs. a control: an LED
        // "Clipping" shows the state, while a button's job is the clearing.
        if !isIndicatorType(type) {
            if noun == CS_NOUN_CLIP { return "Clear Clipping" }
            if noun == CS_NOUN_DAC_MUTE_TEST { return "Test DAC Mute" }
            if noun == CS_NOUN_PRESET_RELOAD { return "Reload Preset" }
        }
        // Trigger only, so it never shows as an indicator.
        if noun == CS_NOUN_PRESET_SAVE { return "Save Preset" }
        switch noun {
        case CS_NOUN_USER_VOLUME:        return "Volume"
        case CS_NOUN_MASTER_VOLUME:      return "Master Volume"
        case CS_NOUN_USER_MUTE:          return "Mute"
        case CS_NOUN_LOUDNESS:           return "Loudness"
        case CS_NOUN_CROSSFEED:          return "Crossfeed"
        case CS_NOUN_LEVELLER:           return "Volume Leveller"
        case CS_NOUN_PRESET:             return "Preset"
        case CS_NOUN_INPUT_SOURCE:       return "Input Source"
        case CS_NOUN_CLIP:               return "Clipping"
        case CS_NOUN_EQ_BYPASS:          return "EQ Bypass"
        case CS_NOUN_LG_SYNC:            return "LG Sound Sync"
        case CS_NOUN_CROSSFEED_PRESET:   return "Crossfeed Preset"
        case CS_NOUN_CROSSFEED_ITD:      return "Crossfeed ITD"
        case CS_NOUN_LEVELLER_AMOUNT:    return "Leveller Amount"
        case CS_NOUN_LEVELLER_SPEED:     return "Leveller Speed"
        case CS_NOUN_LEVELLER_LOOKAHEAD: return "Leveller Lookahead"
        case CS_NOUN_PREAMP:             return "Input Preamp"
        case CS_NOUN_OUTPUT_GAIN:        return "Output Gain"
        case CS_NOUN_OUTPUT_MUTE:        return "Output Mute"
        case CS_NOUN_OUTPUT_ENABLE:      return "Output Enable"
        case CS_NOUN_FILTER_FREQ:        return "Filter Frequency"
        case CS_NOUN_FILTER_GAIN:        return "Filter Gain"
        case CS_NOUN_FILTER_Q:           return "Filter Q"
        case CS_NOUN_FILTER_TYPE:        return "Filter Type"
        case CS_NOUN_FILTER_BYPASS:      return "Filter Bypass"
        case CS_NOUN_SIGGEN:             return "Signal Generator"
        case CS_NOUN_DAC_MUTE_TEST:      return "DAC Mute Test"
        case CS_NOUN_CLIP_CH:            return "Channel Clipping"
        case CS_NOUN_LEVEL:              return "Channel Level"
        case CS_NOUN_SPDIF_LOCK:         return "S/PDIF Lock"
        case CS_NOUN_SAMPLE_RATE:        return "Sample Rate"
        case CS_NOUN_USB_STREAMING:      return "USB Streaming"
        case CS_NOUN_ADAT_ACTIVE:        return "ADAT Active"
        case CS_NOUN_LG_PRESENT:         return "LG Source Present"
        case CS_NOUN_LG_MUTED:           return "LG Muted"
        case CS_NOUN_UPMIX:              return "Upmixer"
        case CS_NOUN_UPMIX_CENTER_MODE:  return "Upmixer Centre Mode"
        case CS_NOUN_UPMIX_SURROUND_MODE: return "Upmixer Surround Mode"
        case CS_NOUN_UPMIX_STRENGTH:     return "Upmixer Strength"
        case CS_NOUN_UPMIX_WIDTH:        return "Upmixer Width"
        case CS_NOUN_UPMIX_PRESENCE:     return "Upmixer Presence"
        case CS_NOUN_PSYBASS:            return "Psychoacoustic Bass"
        case CS_NOUN_PSYBASS_CUTOFF:     return "Psych Bass Cutoff Frequency"
        case CS_NOUN_PSYBASS_HARMONICS:  return "Psych Bass Harmonics"
        case CS_NOUN_PSYBASS_DRIVE:      return "Psych Bass Drive"
        case CS_NOUN_PSYBASS_CHARACTER:  return "Psych Bass Character"
        case CS_NOUN_PSYBASS_ORIGINAL:   return "Psych Bass Original Level"
        case CS_NOUN_SUBHARM:            return "Subharmonic Synthesizer"
        case CS_NOUN_SUBHARM_LOW:        return "Subharm 24-36 Hz Level"
        case CS_NOUN_SUBHARM_HIGH:       return "Subharm 36-56 Hz Level"
        case CS_NOUN_SUBHARM_TOP:        return "Subharm 56-80 Hz Level"
        case CS_NOUN_SUBHARM_BOOST:      return "Subharm LF Boost"
        case CS_NOUN_SUBHARM_SELECT:     return "Subharm Selectivity"
        case CS_NOUN_SUBHARM_DEPTH:      return "Subharm Selectivity Depth"
        case CS_NOUN_SUBHARM_HOLD:       return "Subharm Selectivity Hold"
        case CS_NOUN_SUBHARM_CEILING:    return "Subharm Sub Ceiling"
        case CS_NOUN_SUBHARM_LINK:       return "Subharm Pair Link"
        case CS_NOUN_SUBHARM_SOLO:       return "Subharm Solo"
        case CS_NOUN_TUBE:               return "Tube Modeller"
        case CS_NOUN_TUBE_DRIVE:         return "Tube Drive"
        case CS_NOUN_TUBE_TYPE:          return "Tube Type"
        case CS_NOUN_TUBE_MIX:           return "Tube Mix"
        case CS_NOUN_LIMITER:            return "Output Limiter"
        case CS_NOUN_LIMITER_THRESHOLD:  return "Limiter Threshold"
        case CS_NOUN_LIMITER_RELEASE:    return "Limiter Release"
        case CS_NOUN_LIMITER_LINK:       return "Limiter Link Group"
        case CS_NOUN_LIMITER_GR:         return "Limiter Gain Reduction"
        case CS_NOUN_OUTPUT_DELAY:       return "Output Delay"
        case CS_NOUN_OUTPUT_LATENCY:     return "Target Latency"
        case CS_NOUN_PRESET_RELOAD:      return "Preset Reload"
        case CS_NOUN_LOUDNESS_SPL:       return "Loudness Reference SPL"
        case CS_NOUN_LOUDNESS_INTENSITY: return "Loudness Intensity"
        case CS_NOUN_INPUT_LEVEL_MAX:    return "Input Signal Level"
        case CS_NOUN_MACRO:              return isIndicatorType(type) ? "Running Macro" : "Macro"
        case CS_NOUN_CPU_LOAD:           return "CPU Load"
        case CS_NOUN_DISPLAY_PAGE:       return "Show Page"
        case CS_NOUN_DISPLAY_EDIT:       return "Allow Editing"
        case CS_NOUN_PAGE_VALUE:         return "Browse/Adjust"
        // Named after what they do, not what they are: "Aux Output" would be a
        // second word for the target the picker already shows.
        case CS_NOUN_AUX:                return "Aux Switch"
        case CS_NOUN_AUX_LEVEL:          return "Aux Level"
        default:                         return "Parameter \(noun)"
        }
    }

    private func actionName(_ action: Int, noun: Int) -> String {
        let isEnum = (nounDesc(noun)?.kind ?? CS_KIND_BOOL) == CS_KIND_ENUM
        // Browse/Adjust is not stepping a list: unarmed it moves a page, armed
        // it moves the shown value (and on a bool page the firmware reads up as
        // on, down as off).  A direction is the only honest label for that.
        if noun == CS_NOUN_PAGE_VALUE {
            if action == CS_ACT_INC { return "Up" }
            if action == CS_ACT_DEC { return "Down" }
        }
        switch action {
        case CS_ACT_ADJUST:     return "Adjust"
        case CS_ACT_STEP:       return "Step"
        case CS_ACT_INC:        return isEnum ? "Next" : "Increase"
        case CS_ACT_DEC:        return isEnum ? "Previous" : "Decrease"
        case CS_ACT_TOGGLE:     return "Toggle"
        case CS_ACT_SET:        return "Set value"
        case CS_ACT_FOLLOW:     return "Follow position"
        case CS_ACT_TRIGGER:    return "Trigger"
        case CS_ACT_IND_EQUALS: return "Indicate"
        case CS_ACT_MOMENTARY:  return "Hold"
        case CS_ACT_IND_ABOVE:  return "Indicate above"
        case CS_ACT_IND_LEVEL:  return "Show level"
        default:                return "Action \(action)"
        }
    }

    /// One-line plain-language summary of the whole binding, plus the condition
    /// timing when it carries any: a delayed LED behaves nothing like an
    /// immediate one, and the collapsed card shows only this line.
    private func verbPhrase(_ b: CsBinding) -> String {
        var phrase = actionPhrase(b)
        if b.onDelay != 0 || b.offDelay != 0 {
            var parts: [String] = []
            if b.onDelay != 0 { parts.append("\(fmtDelay(b.onDelay)) on") }
            if b.offDelay != 0 { parts.append("\(fmtDelay(b.offDelay)) off") }
            phrase += " Delayed \(parts.joined(separator: ", "))."
        }
        // A capped LED looks broken next to an uncapped one, so the collapsed
        // card says so rather than leaving it to be found in the editor.
        if b.baseBright != 0 && b.baseBright < CS_LED_BRIGHT_MAX {
            phrase += " Up to \(b.baseBright)% bright."
        }
        return phrase
    }

    /// A delay in the same words its fields use: whole minutes and seconds, so
    /// the summary and the editor cannot disagree about what is set.
    private func fmtDelay(_ raw: UInt16) -> String {
        let total = Int(raw) / 10
        let m = total / 60
        let s = total % 60
        if m == 0 { return "\(s) s" }
        return s == 0 ? "\(m) min" : "\(m) min \(s) s"
    }

    private func actionPhrase(_ b: CsBinding) -> String {
        if Int(b.type) == CS_TYPE_IR { return "Receives commands from an IR remote." }
        if isAuxType(Int(b.type)) {
            let boots = b.extras & CS_AUX_X_BOOT_SAVED != 0 ? "comes back as last saved"
                      : (b.extras & CS_AUX_X_BOOT_ON != 0 ? "starts on" : "starts off")
            let what = Int(b.type) == CS_TYPE_AUX_PWM ? "Dimmable output" : "On/off output"
            return "\(what) on GPIO \(b.gpio0), \(boots)."
        }
        if Int(b.type) == CS_TYPE_DISPLAY {
            return "\(csDisplayModelName(Int(b.index))) on I2C, address 0x\(String(displayAddress(b), radix: 16, uppercase: true))."
        }
        if Int(b.noun) == CS_NOUN_PAGE_VALUE { return pageValuePhrase(b) }
        if Int(b.noun) == CS_NOUN_DISPLAY_PAGE { return displayPagePhrase(b) }
        let noun = nounName(Int(b.noun), forType: Int(b.type)) + targetSuffix(b)
        let isEnum = (nounDesc(Int(b.noun))?.kind ?? CS_KIND_BOOL) == CS_KIND_ENUM
        let press = pressWord(b)
        switch Int(b.action) {
        case CS_ACT_ADJUST:     return "Turn to set \(noun)."
        case CS_ACT_STEP:       return "Turn to step \(noun)."
        case CS_ACT_INC:        return isEnum ? "\(press) to select the next \(noun)." : "\(press) to raise \(noun)."
        case CS_ACT_DEC:        return isEnum ? "\(press) to select the previous \(noun)." : "\(press) to lower \(noun)."
        case CS_ACT_TOGGLE:     return "\(press) to toggle \(noun)."
        case CS_ACT_SET:        return "\(press) to set \(noun)."
        case CS_ACT_MOMENTARY:  return "Hold to engage \(noun); releases when let go."
        case CS_ACT_FOLLOW:     return "\(noun) follows the switch position."
        // The noun name carries the verb for a trigger ("Clear Clipping").
        case CS_ACT_TRIGGER:    return "\(press) to \(noun.lowercased())."
        case CS_ACT_IND_EQUALS: return "Lights to indicate \(noun)."
        case CS_ACT_IND_ABOVE:  return "Lights when \(noun) is above a level."
        case CS_ACT_IND_LEVEL:  return "Brightness follows \(noun)."
        default:                return ""
        }
    }

    /// True when editing is gated, some control depends on that gate, and
    /// nothing on the device can lift it.
    private var displayEditingUnreachable: Bool {
        guard vm.csDisplayCfg.flags & CS_DCFG_EDIT_GATED != 0 else { return false }
        return usesNoun(CS_NOUN_PAGE_VALUE) && !canArmEditing
    }

    /// Whether any control or remote key drives `noun`.  Drafts count alongside
    /// the live bindings so a staged edit is not nagged about before Apply.
    private func usesNoun(_ noun: Int) -> Bool {
        let slots = (0..<slotCount).contains { slot in
            (drafts[slot].isConfigured && Int(drafts[slot].noun) == noun)
                || (vm.csBindings[slot].isConfigured && Int(vm.csBindings[slot].noun) == noun)
        }
        if slots { return true }
        return (0..<CS_MAX_IR_COMMANDS).contains { sub in
            (irDrafts[sub].isConfigured && Int(irDrafts[sub].noun) == noun)
                || (vm.csIrCommands[sub].isConfigured && Int(vm.csIrCommands[sub].noun) == noun)
        }
    }

    /// Whether anything can actually arm editing: a control, a remote key, or a
    /// macro step that writes the noun.  An LED bound to it only reports the
    /// state, so indicator actions do not count.
    private var canArmEditing: Bool {
        func writes(_ noun: UInt8, _ action: UInt8) -> Bool {
            guard Int(noun) == CS_NOUN_DISPLAY_EDIT else { return false }
            let a = Int(action)
            return a != CS_ACT_IND_EQUALS && a != CS_ACT_IND_ABOVE && a != CS_ACT_IND_LEVEL
        }
        if (0..<slotCount).contains(where: { writes(drafts[$0].noun, drafts[$0].action)
                                          || writes(vm.csBindings[$0].noun, vm.csBindings[$0].action) }) {
            return true
        }
        if (0..<CS_MAX_IR_COMMANDS).contains(where: { writes(irDrafts[$0].noun, irDrafts[$0].action)
                                                   || writes(vm.csIrCommands[$0].noun, vm.csIrCommands[$0].action) }) {
            return true
        }
        // A macro step can arm it too, and a button firing that macro is then
        // the arm control.
        return (0..<CS_MAX_MACROS).contains { m in
            macroDrafts[m].activeSteps.contains { writes($0.noun, $0.action) }
                || vm.csMacros[m].activeSteps.contains { writes($0.noun, $0.action) }
        }
    }

    /// The page noun names the panel, not a list position: the generic enum
    /// wording ("select the next Show Page") reads as nonsense once the noun
    /// itself says "show".
    private func displayPagePhrase(_ b: CsBinding) -> String {
        let press = pressWord(b)
        switch Int(b.action) {
        case CS_ACT_STEP:       return "Turn to move through the pages on screen."
        case CS_ACT_INC:        return "\(press) to show the next page."
        case CS_ACT_DEC:        return "\(press) to show the previous page."
        case CS_ACT_SET:        return "\(press) to show a set page."
        case CS_ACT_IND_EQUALS: return "Lights while a set page is on screen."
        default:                return ""
        }
    }

    /// Browse/Adjust does two jobs, and which one a control gets depends on the
    /// panel's own gate: with "Arm Before Editing" off it only ever adjusts, so
    /// a summary promising page browsing would be describing another config.
    private func pageValuePhrase(_ b: CsBinding) -> String {
        let gated = vm.csDisplayCfg.flags & CS_DCFG_EDIT_GATED != 0
        let press = pressWord(b)
        switch Int(b.action) {
        case CS_ACT_STEP:
            return gated ? "Turn to move through pages, or to adjust the shown value once editing is armed."
                         : "Turn to adjust the shown value."
        case CS_ACT_INC:
            return gated ? "\(press) for the next page, or to raise the shown value once editing is armed."
                         : "\(press) to raise the shown value."
        case CS_ACT_DEC:
            return gated ? "\(press) for the previous page, or to lower the shown value once editing is armed."
                         : "\(press) to lower the shown value."
        // Toggle is the one action here the device cannot validate up front: the
        // page it lands on is not known until the press, and the firmware
        // silently no-ops it on anything but an on/off item.
        case CS_ACT_TOGGLE:
            return gated ? "\(press) to toggle the shown value, once editing is armed. Only acts on a page showing an on/off setting."
                         : "\(press) to toggle the shown value. Only acts on a page showing an on/off setting."
        default:
            return ""
        }
    }

    /// "Press" / "Long-press" / "Double-press" for a button binding's gesture.
    private func pressWord(_ b: CsBinding) -> String {
        guard Int(b.type) == CS_TYPE_BUTTON else { return "Press" }
        switch b.event {
        case CS_EVENT_LONG:   return "Long-press"
        case CS_EVENT_DOUBLE: return "Double-press"
        default:              return "Press"
        }
    }

    /// " (Output 1)" / " (Band 3)" suffix for a targeted binding's summary.
    /// A grouped binding names the group instead of a channel - `target` means
    /// something entirely different in that state.
    private func targetSuffix(_ b: CsBinding) -> String {
        guard let nd = nounDesc(Int(b.noun)), nd.isTargeted else { return "" }
        var s = b.flags & CS_FLAG_GROUP != 0
            ? " (\(vm.csGroupName(Int(b.target)))"
            : " (\(targetName(nd, Int(b.target)))"
        if nd.hasBand { s += ", \(bandName(Int(b.index)))" }
        return s + ")"
    }

    private func boolLabel(_ noun: Int, on: Bool) -> String {
        switch noun {
        case CS_NOUN_CLIP, CS_NOUN_CLIP_CH: return on ? "Clipping" : "Not clipping"
        case CS_NOUN_USER_MUTE, CS_NOUN_OUTPUT_MUTE, CS_NOUN_LG_MUTED: return on ? "Muted" : "Unmuted"
        case CS_NOUN_SPDIF_LOCK:  return on ? "Locked" : "Unlocked"
        case CS_NOUN_USB_STREAMING, CS_NOUN_ADAT_ACTIVE, CS_NOUN_SIGGEN: return on ? "Active" : "Idle"
        case CS_NOUN_LG_PRESENT:  return on ? "Present" : "Absent"
        default:                  return on ? "On" : "Off"
        }
    }

    private func enumValueLabel(noun: Int, value: Int) -> String {
        switch noun {
        case CS_NOUN_MACRO:
            return vm.csMacroName(value)
        case CS_NOUN_PRESET:
            let name = (value >= 0 && value < vm.presetNames.count) ? vm.presetNames[value] : ""
            return name.isEmpty ? "Preset \(value + 1)" : "Preset \(value + 1) - \(name)"
        case CS_NOUN_INPUT_SOURCE:
            // Shared with the Inputs page, so a firmware that grows the source
            // enum (optional S/PDIF, ADAT) still reads correctly here.
            return vm.inputSourceTitle(value)
        case CS_NOUN_SAMPLE_RATE:
            let names = ["44.1 kHz", "48 kHz", "96 kHz"]
            return (value >= 0 && value < names.count) ? names[value] : "Rate \(value)"
        case CS_NOUN_LEVELLER_SPEED:
            let names = ["Slow", "Medium", "Fast"]
            return (value >= 0 && value < names.count) ? names[value] : "Speed \(value)"
        case CS_NOUN_CROSSFEED_PRESET:
            let names = ["Default", "Chu Moy", "Meier", "Custom"]
            return (value >= 0 && value < names.count) ? names[value] : "Preset \(value)"
        case CS_NOUN_UPMIX_CENTER_MODE:
            // Caps v5 appended Off as value 2 (the surround enum puts Off first).
            let names = ["Sinner", "Logician", "Off"]
            return (value >= 0 && value < names.count) ? names[value] : "Mode \(value)"
        case CS_NOUN_UPMIX_SURROUND_MODE:
            let names = ["Off", "Sinner", "Logician"]
            return (value >= 0 && value < names.count) ? names[value] : "Mode \(value)"
        case CS_NOUN_TUBE_TYPE:
            return tubeTypeName(value)
        case CS_NOUN_LIMITER_LINK:
            return limiterLinkGroupName(value)
        case CS_NOUN_OUTPUT_LATENCY:
            // Nominal target, not the effective one: the noun steps the
            // requested option whatever the source makes of it.
            if let option = vm.outputLatencyOptions.first(where: { Int($0.id) == value + 1 }) {
                return formatLatencyMs(option.latencyUs)
            }
            let names = ["0.67 ms", "1 ms", "2 ms", "3 ms", "4 ms", "6 ms", "8 ms"]
            return (value >= 0 && value < names.count) ? names[value] : "Option \(value + 1)"
        case CS_NOUN_FILTER_TYPE:
            let names = ["Flat", "Peaking", "Low Shelf", "High Shelf", "High Cut",
                         "Low Cut", "Notch", "All Pass", "All Pass (1st)",
                         "Low Shelf (1st)", "High Shelf (1st)"]
            return (value >= 0 && value < names.count) ? names[value] : "Type \(value)"
        default:
            return "\(value)"
        }
    }

    /// What a target picker is choosing between.  Every noun but the aux pair
    /// addresses a channel; an aux noun addresses one of the auxiliary outputs,
    /// which are not channels and can never take a group, so the picker has to
    /// stop saying "Channel" for them.
    private func targetNoun(_ nd: CsNounDesc) -> String {
        nd.targetKind == CS_TARGET_AUX ? "Auxiliary Output" : "Channel"
    }
    private func targetNounPlural(_ nd: CsNounDesc) -> String {
        nd.targetKind == CS_TARGET_AUX ? "Auxiliary Outputs" : "Channels"
    }

    /// Display name for a targeted noun's channel address (`target` byte).
    private func targetName(_ nd: CsNounDesc, _ target: Int) -> String {
        func dsp(_ c: Int) -> String {
            (c >= 0 && c < vm.channelNames.count && !vm.channelNames[c].isEmpty)
                ? vm.channelNames[c] : "Channel \(c + 1)"
        }
        switch nd.targetKind {
        case CS_TARGET_INPUT_CH:
            return dsp(target)
        case CS_TARGET_OUTPUT_CH:
            return dsp(target + vm.chOut1)
        case CS_TARGET_AUX:
            // Not a channel at all: the user's own name for the aux output,
            // falling back to the "Aux N" the device's display pages use.
            return vm.csAuxName(target)
        default: // DSP_CH / DSP_BAND
            return dsp(target)
        }
    }

    /// Display name for a filter band index (PEQ 0-9, crossover 20-23).
    private func bandName(_ band: Int) -> String {
        if band >= 20 && band <= 23 { return "Crossover \(band - 19)" }
        return "Band \(band + 1)"
    }

    private func pinDetail(_ type: Int) -> String {
        switch type {
        case CS_TYPE_POT:                    return "ADC-capable pin, wiper to the pin."
        case CS_TYPE_LED, CS_TYPE_LED_PWM:   return "Output pin driving the LED."
        case CS_TYPE_IR:                     return "GPIO wired to the receiver module's OUT (VCC to 3V3, GND to GND)."
        case CS_TYPE_AUX_OUT:                return "Output pin driving the relay or MOSFET input."
        case CS_TYPE_AUX_PWM:                return "PWM output pin driving the dimmer or fan input."
        default:                             return "Wired between this GPIO and GND."
        }
    }

    private func invertTitle(_ type: Int) -> String {
        switch type {
        case CS_TYPE_LED, CS_TYPE_LED_PWM:   return "Active-Low LED"
        case CS_TYPE_POT, CS_TYPE_ENCODER:   return "Pull-Down Wiring"
        case CS_TYPE_IR:                     return "Idle-Low Receiver"
        case CS_TYPE_AUX_OUT, CS_TYPE_AUX_PWM: return "Active-Low Output"
        default:                             return "Active-High Wiring"
        }
    }

    private func invertDetail(_ type: Int) -> String {
        switch type {
        case CS_TYPE_LED:
            return "Drive the pin low to light the LED (LED wired to 3V3 through a resistor)."
        case CS_TYPE_LED_PWM:
            return "Invert the PWM duty for an LED wired to 3V3 through a resistor."
        case CS_TYPE_POT, CS_TYPE_ENCODER:
            return "Wire the common terminal to 3V3 instead of GND (internal pull-down)."
        case CS_TYPE_IR:
            return "The receiver idles low and pulls high on a mark; default is the usual idle-high, active-low module."
        case CS_TYPE_AUX_OUT:
            return "Drive the pin low to switch the load on, which is what most relay and opto-isolator boards expect."
        case CS_TYPE_AUX_PWM:
            return "Invert the PWM duty for a driver that switches on when the pin goes low."
        default:
            return "Component wired to 3V3 with the internal pull-down; default is to GND with pull-up."
        }
    }

    private func fmtDb(_ v: Float) -> String {
        String(format: "%.1f dB", v)
    }

    /// Format a natural-unit value with its unit symbol (Hz integer, Q two
    /// decimals, dB/percent one decimal).
    private func fmtUnit(_ v: Float, _ unit: UInt8) -> String {
        switch unit {
        case CS_UNIT_HZ:      return String(format: "%.0f Hz", v)
        case CS_UNIT_Q:       return String(format: "Q %.2f", v)
        case CS_UNIT_PERCENT: return String(format: "%.0f %%", v)
        case CS_UNIT_DB:      return String(format: "%.1f dB", v)
        case CS_UNIT_MS:      return String(format: "%.2f ms", v)
        case CS_UNIT_MS_LOG:  return String(format: "%.0f ms", v)
        default:              return String(format: "%.0f", v)
        }
    }

    /// Scroll-wheel / field increment appropriate to a unit.
    private func unitScrollStep(_ unit: UInt8) -> Float {
        switch unit {
        case CS_UNIT_HZ, CS_UNIT_MS_LOG: return 10
        case CS_UNIT_Q:       return 0.1
        case CS_UNIT_PERCENT: return 1
        case CS_UNIT_MS:      return 0.1
        default:              return 0.5   // dB
        }
    }

    /// Field decimal places appropriate to a unit (Hz/percent whole, Q/ms fine).
    private func unitDecimals(_ unit: UInt8) -> Int {
        switch unit {
        case CS_UNIT_HZ, CS_UNIT_PERCENT, CS_UNIT_MS_LOG: return 0
        case CS_UNIT_Q, CS_UNIT_MS:       return 2
        default:                          return 1   // dB
        }
    }

    /// Smallest step a unit's step field may carry.  The 8.8 encoding resolves
    /// 1/256, so ms (default step 0.1) can go finer than the other units.
    private func unitMinStep(_ unit: UInt8) -> Float {
        unit == CS_UNIT_MS ? 0.01 : 0.1
    }

    /// Why a stored-but-enabled binding isn't running (from its slot health code).
    private func inactiveReason(_ slot: Int) -> String {
        let code = vm.csStatus.slotHealth(slot)
        let base = statusMessage(code).message
        return "Not running: \(base.lowercased()) Reassign the conflicting pin, then apply."
    }

    /// Map a PIN_CONFIG_* / CS_STATUS_* apply outcome to inline feedback.
    private func statusMessage(_ code: UInt8) -> (message: String, isError: Bool) {
        switch code {
        case PIN_CONFIG_SUCCESS:        return ("Applied", false)
        case PIN_CONFIG_INVALID_PIN:    return ("A pin is out of range, or an encoder's two pins are equal", true)
        case PIN_CONFIG_PIN_IN_USE:     return ("A pin is already claimed by another peripheral or binding", true)
        case CS_STATUS_INVALID_TYPE:    return ("Unsupported component type", true)
        case CS_STATUS_INVALID_NOUN:    return ("Unsupported function", true)
        case CS_STATUS_INVALID_ACTION:  return ("That action isn't allowed for this component and function", true)
        case CS_STATUS_INVALID_VALUE:   return ("A value, step, range, or flag is out of bounds", true)
        case CS_STATUS_PIN_NOT_ADC:     return ("A potentiometer must use an ADC-capable pin", true)
        case CS_STATUS_INVALID_SLOT:    return ("Invalid slot", true)
        case CS_STATUS_PENDING:         return ("Still applying, please retry", true)
        case CS_STATUS_INVALID_TARGET:  return ("The selected channel or band isn't valid for this function", true)
        case CS_STATUS_INVALID_EVENT:   return ("That press gesture isn't allowed here", true)
        case CS_STATUS_PWM_CONFLICT:    return ("This PWM pin conflicts with another dimmable LED or output", true)
        case CS_STATUS_EVENT_IN_USE:    return ("Another button already uses this GPIO and gesture", true)
        case CS_STATUS_BUSY:            return ("The device was busy; please try again", true)
        case CS_STATUS_FLASH_ERROR:     return ("The device could not write to flash", true)
        case CS_STATUS_IR_IN_USE:       return ("Another slot already holds the IR receiver (one per device)", true)
        case CS_STATUS_NO_IR:           return ("Add an IR receiver before learning a remote button", true)
        case CS_STATUS_INVALID_GROUP:   return ("That group is empty, missing, or holds the wrong kind of channel", true)
        case CS_STATUS_INVALID_MACRO:   return ("Invalid macro or step count", true)
        case CS_STATUS_INVALID_STEP:    return ("A macro step isn't valid", true)
        case CS_STATUS_DISPLAY_IN_USE:  return ("Another slot already holds the display (one per device)", true)
        case CS_STATUS_PIN_NOT_I2C:     return ("SDA and SCL must be an even/odd GPIO pair on the same I2C bus", true)
        case CS_STATUS_I2C_IN_USE:      return ("That I2C bus belongs to the I2C control interface", true)
        case CS_STATUS_INVALID_PAGE:    return ("That display page isn't valid", true)
        case CS_STATUS_INVALID_AUX:     return ("The target isn't an auxiliary output, or a level control needs a dimmable one", true)
        default:                        return ("Failed to apply the binding", true)
        }
    }
}

// MARK: - Hardware Settings Tab

/// The filled name field shared by the source-name and board-name rows, with
/// the orange not-saved dot to its left and a clear button inside.
private struct DraftNameField: View {
    let name: Binding<String>
    let edited: Bool
    let clearHelp: String
    @FocusState private var focused: Bool
    /// The field's own text.  A focused NSTextField ignores a binding that
    /// rewrites what was typed, so the filtering has to write back here.
    @State private var text = ""

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color.orange)
                .frame(width: 6, height: 6)
                .opacity(edited ? 1 : 0)
                .help("Not saved yet")
            HStack(spacing: 4) {
                TextField("Name", text: $text, prompt: Text("Add a name"))
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .focused($focused)
                    .onSubmit { focused = false }
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .help(clearHelp)
                .opacity(text.isEmpty ? 0 : 1)
                .disabled(text.isEmpty)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(width: 190)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(focused ? 0.09 : 0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(focused ? 0.7 : 0), lineWidth: 1)
            )
            .animation(.easeOut(duration: 0.12), value: focused)
        }
        .onAppear { text = name.wrappedValue }
        .onChange(of: text) { _, typed in
            let clean = DSPViewModel.sanitizeInputSourceName(typed)
            if clean != typed { text = clean; return }
            if clean != name.wrappedValue { name.wrappedValue = clean }
        }
        // A rename from elsewhere, a revert or a device switch.
        .onChange(of: name.wrappedValue) { _, stored in
            if stored != text { text = stored }
        }
    }
}

/// One source-name row: the source's identity on the left, its editable name
/// on the right. Typing only edits the Settings draft; the shared bar saves it.
private struct InputSourceNameRow: View {
    /// Row identity of its own type, so it never equals another row's Int id.
    struct ID: Hashable, Identifiable {
        let source: Int
        var id: Self { self }
    }

    let source: Int
    @ObservedObject private var vm = AppState.shared.viewModel
    @ObservedObject private var coordinator = SettingsSaveCoordinator.shared

    var body: some View {
        let name = coordinator.sourceNameBinding(source)
        let edited = coordinator.pendingSourceNames[source] != nil
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(vm.builtInInputSourceTitle(source))
                Text(detail)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 12)
            DraftNameField(name: name, edited: edited, clearHelp: "Use the built-in name")
        }
        .padding(.vertical, 2)
    }

    private var icon: String {
        switch source {
        case INPUT_SOURCE_USB:  return "laptopcomputer"
        case INPUT_SOURCE_I2S:  return "waveform.path"
        case INPUT_SOURCE_ADAT: return "fibrechannel"
        case INPUT_SOURCE_BLUETOOTH: return "dot.radiowaves.left.and.right"
        default:                return "arrow.down.to.line"
        }
    }

    /// Where the source physically comes in, so similar sources can be told apart.
    private var detail: String {
        switch source {
        case INPUT_SOURCE_USB:  return "Audio from the computer"
        case INPUT_SOURCE_I2S:  return "External I2S device"
        case INPUT_SOURCE_BLUETOOTH: return "From paired devices"
        case INPUT_SOURCE_ADAT:
            // 0xFF is the firmware's "no pin assigned" sentinel, not a GPIO.
            return vm.adatInputPin == ADAT_INPUT_PIN_UNSET
                ? "Lightpipe, no pin assigned"
                : "Lightpipe on GPIO \(vm.adatInputPin)"
        default:
            guard let idx = vm.spdifIndex(forSource: source) else { return "" }
            let pin: UInt8? = idx == 0 ? vm.spdifRxPin
                : (vm.spdifRxPinsExt.indices.contains(idx - 1) ? vm.spdifRxPinsExt[idx - 1] : nil)
            return pin.map { "Receiver on GPIO \($0)" } ?? "S/PDIF receiver"
        }
    }
}

struct HardwareSettingsTab: View {
    /// Which hardware section this instance renders, so each can live on its
    /// own sidebar page while sharing this struct's helpers and pin-conflict
    /// bookkeeping.
    enum Page { case outputs, i2s, spdif }
    var section: Page = .outputs
    /// Tests pass a section on fake radio models; nil shows the app's own on radio builds.
    private var bluetoothOverride: BluetoothInputSection?

    init(section: Page = .outputs, bluetoothOverride: BluetoothInputSection? = nil) {
        self.section = section
        self.bluetoothOverride = bluetoothOverride
    }

    private var bluetoothSection: BluetoothInputSection? {
        if let bluetoothOverride { return bluetoothOverride }
        guard BluetoothInputSection.isSupported(vm) else { return nil }
        return BluetoothInputSection(adoption: AppState.shared.wifiAdoption,
                                     switches: AppState.shared.wirelessSwitches,
                                     readOnly: !WirelessSettingsTab.isLocalUSB(),
                                     isInputSource: vm.inputSource == INPUT_SOURCE_BLUETOOTH)
    }

    @ObservedObject private var vm = AppState.shared.viewModel
    @ObservedObject private var linkStatus = AppState.shared.linkStatus

    private func wiredOnly(_ command: VendorCommand) -> Bool { !linkStatus.isAvailable(command, set: true) }
    @ObservedObject private var telemetry = AppState.shared.viewModel.telemetry
    @State private var statusMessage: String?
    @State private var statusIsError = false

    /// Inline success/error feedback for pin changes, shown on whichever
    /// hardware page is active.
    @ViewBuilder
    private var statusRow: some View {
        if let message = statusMessage {
            HStack(spacing: 6) {
                Image(systemName: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundColor(statusIsError ? .orange : .green)
                    .font(.caption)
                Text(message)
                    .font(.caption)
                    .foregroundColor(statusIsError ? .orange : .secondary)
            }
        }
    }

    private struct PinOutput: Identifiable {
        let id: Int       // output slot
        let name: String
        let detail: String
        let icon: String
        let defaultPin: UInt8
        let color: Color
    }

    private var mck256UnsupportedAtCurrentRate: Bool {
        telemetry.sampleRateHz >= 96000
    }

    private var sampleRateLabel: String {
        if telemetry.sampleRateHz == 0 {
            return "unknown sample rate"
        }
        return String(format: "%.1f kHz", Double(telemetry.sampleRateHz) / 1000.0)
    }

    private var visiblePinOutputs: [PinOutput] {
        let numSlots = vm.numOutputSlots
        let matrixOutputs = MatrixOutput.visible(for: vm.platformName, slotTypes: vm.outputSlotTypes)
        return (0..<numSlots).map { slot -> PinOutput in
            let type = vm.outputSlotTypes[slot]
            let color = matrixOutputs[slot * 2 + 1].color // R channel color
            return PinOutput(
                id: slot,
                name: "Output \(slot + 1)",
                detail: type == OUTPUT_TYPE_PWM ? "PWM" : type == OUTPUT_TYPE_I2S ? "I2S" : "S/PDIF",
                icon: type == OUTPUT_TYPE_PWM ? "waveform" : type == OUTPUT_TYPE_I2S ? "headphones" : "wave.3.right",
                defaultPin: OUTPUT_PIN_DEFAULTS[slot],
                color: color
            )
        }
    }

    /// Whether the connected device's hardware allows slot `slot` to be
    /// I2S given the current state of its dependency parents.  Per
    /// `runtime_output_type_switch_spec.md` §2 (STM32H723 build):
    ///   • Slot 1 = I2S requires Slot 0 = I2S (SAI1_B borrows SAI1_A clocks)
    ///   • Slot 2 = I2S requires Slot 0 = I2S (SAI4_A sync-external to SAI1)
    ///   • Slot 3 = I2S requires Slot 2 = I2S (SAI4_B borrows SAI4_A clocks)
    /// On RP firmware the four slots have no inter-slot constraint, so
    /// the I2S option is always allowed.
    private func i2sAllowedFor(slot: Int) -> Bool {
        guard vm.platformName == "STM32H723" else { return true }
        switch slot {
        case 0:    return true
        case 1, 2: return vm.outputSlotTypes[0] == 1
        case 3:    return vm.outputSlotTypes[2] == 1
        default:   return true
        }
    }

    private var isSTM32: Bool {
        vm.platformName == "STM32H723"
    }

    /// Who holds `pin`, other than `function` at `index`, from the device's claim list.
    private func owner(_ pin: UInt8, _ function: PinFunction? = nil, _ index: Int = 0) -> String? {
        vm.pinOwner(pin, excluding: function, index: index)
    }

    /// A device-driven pin menu.  The mode follows the function's in-use flag
    /// unless the caller knows better; `blocked` adds a local, non-pin reason
    /// to the device's own function status.
    private func pinMenu(_ key: PinAvailKey, function: PinFunction, index: Int = 0, current: UInt8?,
                         mode: PinPickerMode? = nil, blocked: Bool = false,
                         onSelect: @escaping (UInt8) -> Void) -> some View {
        let avail = vm.pinMap.snapshot.avail[key]
        let m = mode ?? ((avail?.flags.contains(.inUse) ?? true) ? .claim : .store)
        let stateBlocked = avail?.status == VC_ERR_STATE_STATUS
        return PinPopUpButton(choices: vm.pinChoices(avail, mode: m, function: function, index: index, current: current),
                              selection: current,
                              enabled: !blocked && !stateBlocked && vm.pinEditUnavailableReason(function) == nil,
                              onSelect: onSelect)
            .help(vm.pinEditUnavailableReason(function) ?? "")
            .frame(width: 92)
    }

    /// Appended to a pin SET's success text: a function that is off stores a
    /// pin another function holds, and cannot be switched on there.
    private func storedPinNote(_ pin: UInt8, _ function: PinFunction, _ index: Int = 0) -> String {
        guard let who = owner(pin, function, index) else { return "" }
        return ". Held by \(who); free it before enabling"
    }

    /// For a function that is off: why switching it on would be refused.
    private func startWarning(_ key: PinAvailKey, function: PinFunction, index: Int = 0, pin: UInt8?) -> String? {
        guard let avail = vm.pinMap.snapshot.avail[key], let pin,
              !avail.flags.contains(.inUse), !avail.flags.contains(.unassigned),
              !avail.flags.contains(.startOK) else { return nil }
        let who = vm.pinBlockReason(pin, avail: avail, function: function, index: index)
        return "GPIO \(pin) is held by \(who). Free it before enabling."
    }

    /// Apply an I2S input channel-count change (already on the main actor; the
    /// SET itself runs off-thread).  A raise can be rejected if a newly-active
    /// pair's pin clashes, or on a stereo-only part — surface the reason.
    private func setI2SChannelCount(_ count: Int) {
        // Captured before the SET so we know which pairs the raise newly
        // activates (the firmware validates exactly those pins).
        let oldCount = vm.i2sInputChannels
        SettingsSaveCoordinator.shared.beginOutputEdit()
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setI2SInputChannels(count)
            DispatchQueue.main.async {
                switch status {
                case PIN_CONFIG_SUCCESS:
                    statusMessage = "I2S input set to \(count) channels (\(count / 2) pair\(count / 2 == 1 ? "" : "s"))"
                    statusIsError = false
                case PIN_CONFIG_PIN_IN_USE where count > oldCount:
                    // The firmware only returns a status byte, so name the
                    // offending pin(s)/owner(s) from the claim list.
                    let conflicts = i2sRaiseConflicts(from: oldCount, to: count)
                    if conflicts.isEmpty {
                        statusMessage = "Can't switch to \(count) channels: a required data pin is already in use. Reassign the new pairs' pins, then try again."
                    } else {
                        statusMessage = "Can't switch to \(count) channels - "
                            + conflicts.joined(separator: "; ")
                            + ". Reassign \(conflicts.count == 1 ? "it" : "them"), then try again."
                    }
                    statusIsError = true
                    vm.fetchI2SInputConfig()
                default:
                    handleI2SInputStatus(status, label: "channel count", gpio: nil)
                }
            }
        }
    }

    /// Data-pin picker row for I2S RX stereo `pair` (input channels 2p+1, 2p+2).
    /// An inactive pair's pin is parked: it reserves nothing until a raise.
    @ViewBuilder
    private func i2sDataPinRow(pair: Int) -> some View {
        HStack {
            Image(systemName: "cable.connector")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text("Serial Data \(pair + 1)")
                    .font(.body)
                Text("GPIO data pin for input channels \(pair * 2 + 1)-\(pair * 2 + 2)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                if pair < vm.i2sActivePairs, vm.i2sRxPins.indices.contains(pair),
                   let warning = startWarning(.i2sRx(pair), function: .i2sRx, index: pair, pin: vm.i2sRxPins[pair]) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }
            Spacer()
            pinMenu(.i2sRx(pair), function: .i2sRx, index: pair,
                    current: vm.i2sRxPins.indices.contains(pair) ? vm.i2sRxPins[pair] : nil) { newPin in
                SettingsSaveCoordinator.shared.beginOutputEdit()
                DispatchQueue.global(qos: .userInitiated).async {
                    let status = vm.setI2SRxPin(pair: pair, newPin)
                    DispatchQueue.main.async {
                        handleI2SInputStatus(status, label: "Serial Data \(pair + 1)", gpio: newPin, pair: pair)
                    }
                }
            }
        }
    }

    /// For a raise from `oldCount` to `newCount` channels, return human-readable
    /// "GPIO N (pair P) is used by <owner>" strings for each newly-activated pair
    /// whose data pin clashes.  Mirrors the firmware's check_i2s_rx_pin with the
    /// new pair count, so newly-activated pairs are also checked against each other.
    private func i2sRaiseConflicts(from oldCount: Int, to newCount: Int) -> [String] {
        // Owners come from the device's claim list, which lists active claims
        // only, so two of the I2S family's own stored pins colliding (the
        // start checks them as one unit) are found by comparing the pins.
        let oldPairs = max(1, oldCount / 2)
        let newPairs = newCount / 2
        var out: [String] = []
        for pair in oldPairs..<newPairs where vm.i2sRxPins.indices.contains(pair) {
            let pin = vm.i2sRxPins[pair]
            if let owner = owner(pin, .i2sRx, pair) {
                out.append("GPIO \(pin) (pair \(pair + 1)) is used by \(owner)")
            } else if let other = (oldPairs..<pair).first(where: { vm.i2sRxPins[$0] == pin }) {
                out.append("GPIO \(pin) is set on both Serial Data \(other + 1) and \(pair + 1)")
            }
        }
        return out
    }

    /// Map a PIN_CONFIG_* status from an I2S input SET into the shared status row,
    /// and resync the UI from the device on any rejection (the device kept its
    /// previous state, so a GET realigns our pickers).  Main-actor only.
    private func handleI2SInputStatus(_ status: UInt8, label: String, gpio: UInt8?, pair: Int? = nil) {
        switch status {
        case PIN_CONFIG_SUCCESS:
            statusMessage = gpio.map { "\(label) set to GPIO \($0)" + storedPinNote($0, .i2sRx, pair ?? 0) } ?? "\(label) updated"
            statusIsError = false
        case PIN_CONFIG_PIN_IN_USE:
            if let g = gpio, let owner = owner(g, .i2sRx, pair ?? 0) {
                statusMessage = "GPIO \(g) is already assigned to \(owner)"
            } else {
                statusMessage = "That pin is already in use"
            }
            statusIsError = true
            vm.fetchI2SInputConfig()
        case PIN_CONFIG_INVALID_PIN:
            statusMessage = gpio.map { "GPIO \($0) isn't available on this device" } ?? "Invalid \(label)"
            statusIsError = true
            vm.fetchI2SInputConfig()
        case PIN_CONFIG_INVALID_OUTPUT:
            statusMessage = "Multichannel I2S isn't supported on this device"
            statusIsError = true
            vm.fetchI2SInputConfig()
        case PIN_CONFIG_OUTPUT_ACTIVE:
            statusMessage = "Can't change the bit clock while an I2S output is active"
            statusIsError = true
            vm.fetchI2SInputConfig()
        default:
            statusMessage = "Failed to set \(label)"
            statusIsError = true
            vm.fetchI2SInputConfig()
        }
    }

    /// Change the I2S clock-pin mode (unified/split) via 0xFE, marking the
    /// output config dirty and mapping the PIN_CONFIG_* status into the status
    /// row.  On rejection we re-GET so the picker snaps back to the live mode.
    private func setI2SClockPinMode(_ mode: UInt8) {
        SettingsSaveCoordinator.shared.beginOutputEdit()
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setI2SClockPinMode(mode)
            DispatchQueue.main.async {
                switch status {
                case PIN_CONFIG_SUCCESS:
                    statusMessage = mode == I2S_CLOCK_PIN_MODE_SPLIT
                        ? "Separate clock pins - slave uses GPIO \(vm.i2sBckPinSlave)/\(vm.i2sBckPinSlave &+ 1)"
                        : "Shared clock pins for master and slave"
                    statusIsError = false
                case PIN_CONFIG_PIN_IN_USE:
                    statusMessage = "Slave clock pair GPIO \(vm.i2sBckPinSlave)/\(vm.i2sBckPinSlave &+ 1) conflicts with another function - move it first"
                    statusIsError = true
                    vm.fetchI2SClockPinMode()
                case PIN_CONFIG_OUTPUT_ACTIVE:
                    statusMessage = "Switch I2S output slots to S/PDIF before changing clock pins"
                    statusIsError = true
                    vm.fetchI2SClockPinMode()
                default:
                    statusMessage = "Failed to change clock pins"
                    statusIsError = true
                    vm.fetchI2SClockPinMode()
                }
            }
        }
    }

    /// Move the slave-mode BCK pair via 0xC2 role 1, marking the output config
    /// dirty and mapping the PIN_CONFIG_* status into the status row.
    private func setI2SSlaveBckPin(_ pin: UInt8) {
        SettingsSaveCoordinator.shared.beginOutputEdit()
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setI2SBckPin(pin, role: I2S_BCK_ROLE_SLAVE)
            DispatchQueue.main.async {
                switch status {
                case PIN_CONFIG_SUCCESS:
                    statusMessage = "Slave BCK pin set to GPIO \(pin), LRCLK = GPIO \(pin &+ 1)"
                    statusIsError = false
                case PIN_CONFIG_PIN_IN_USE:
                    statusMessage = "GPIO \(pin) or \(pin &+ 1) is already in use"
                    statusIsError = true
                    vm.fetchI2SBckPin(role: I2S_BCK_ROLE_SLAVE)
                case PIN_CONFIG_OUTPUT_ACTIVE:
                    statusMessage = "Can't move the slave clock pins while an I2S output is active"
                    statusIsError = true
                    vm.fetchI2SBckPin(role: I2S_BCK_ROLE_SLAVE)
                case PIN_CONFIG_INVALID_PIN:
                    statusMessage = "GPIO \(pin) isn't available on this device"
                    statusIsError = true
                    vm.fetchI2SBckPin(role: I2S_BCK_ROLE_SLAVE)
                default:
                    statusMessage = "Failed to set slave BCK pin"
                    statusIsError = true
                    vm.fetchI2SBckPin(role: I2S_BCK_ROLE_SLAVE)
                }
            }
        }
    }


    /// Map an ADAT SET status byte (enable or pin change) onto the inline
    /// status row, re-syncing local state from the device on any rejection.
    /// `label` is the human-readable action ("enabled" / "disabled" / "pin").
    private func handleAdatStatus(_ status: UInt8, label: String, gpio: UInt8?) {
        switch status {
        case PIN_CONFIG_SUCCESS:
            if label == "pin", let g = gpio {
                statusMessage = "ADAT data pin set to GPIO \(g)" + (vm.adatEnabled ? "" : storedPinNote(g, .adatTx))
            } else {
                statusMessage = "ADAT output \(label)"
            }
            statusIsError = false
        case PIN_CONFIG_PIN_IN_USE:
            if let g = gpio ?? (label == "enabled" ? vm.adatPin : nil), let owner = owner(g, .adatTx) {
                statusMessage = "GPIO \(g) is already assigned to \(owner)"
            } else {
                statusMessage = "That pin is already in use"
            }
            statusIsError = true
            vm.fetchAdatStatus()
        case PIN_CONFIG_INVALID_PIN:
            statusMessage = gpio.map { "GPIO \($0) isn't available on this device" } ?? "Invalid ADAT pin"
            statusIsError = true
            vm.fetchAdatStatus()
        case PIN_CONFIG_INVALID_OUTPUT:
            statusMessage = "ADAT output isn't supported on this device"
            statusIsError = true
            vm.fetchAdatStatus()
        case PIN_CONFIG_WIRED_ONLY:
            statusMessage = "ADAT \(label) not changed. \(DeviceLinkStatus.wiredOnlyHelp)"
            statusIsError = true
            vm.fetchAdatStatus()
        default:
            statusMessage = label == "pin" ? "Failed to set ADAT pin" : "Failed to \(label == "enabled" ? "enable" : "disable") ADAT output"
            statusIsError = true
            vm.fetchAdatStatus()
        }
    }


    /// Map an ADAT input SET status byte (enable / pin / clock mode) onto the
    /// inline status row, re-syncing local state from the device on any rejection.
    /// `label` is the human-readable action ("enabled" / "disabled" / "pin" /
    /// "clock mode").
    private func handleAdatInputStatus(_ status: UInt8, label: String, gpio: UInt8?) {
        switch status {
        case PIN_CONFIG_SUCCESS:
            switch label {
            case "pin":
                statusMessage = gpio.map { "ADAT input pin set to GPIO \($0)" + (vm.adatInputEnabled ? "" : storedPinNote($0, .adatRx)) }
                    ?? "ADAT input pin cleared"
            case "enabled": statusMessage = "ADAT input enabled"
            case "disabled": statusMessage = "ADAT input disabled"
            default:        statusMessage = "ADAT input \(label) updated"
            }
            statusIsError = false
        case PIN_CONFIG_PIN_IN_USE:
            if label == "disabled" {
                statusMessage = "Switch to another input source before disabling ADAT input"
            } else if let g = gpio ?? (label == "enabled" ? vm.adatInputPin : nil), let owner = owner(g, .adatRx) {
                statusMessage = "GPIO \(g) is already assigned to \(owner)"
            } else {
                statusMessage = "That pin is already in use"
            }
            statusIsError = true
            vm.fetchAdatInputConfig()
        case PIN_CONFIG_INVALID_PIN:
            if label == "enabled" {
                statusMessage = "Assign a valid data pin before enabling ADAT input"
            } else {
                statusMessage = gpio.map { "GPIO \($0) isn't available on this device" } ?? "Invalid ADAT input pin"
            }
            statusIsError = true
            vm.fetchAdatInputConfig()
        case PIN_CONFIG_INVALID_OUTPUT:
            statusMessage = "ADAT input isn't supported on this device"
            statusIsError = true
            vm.fetchAdatInputConfig()
        default:
            statusMessage = "Failed to set ADAT input \(label)"
            statusIsError = true
            vm.fetchAdatInputConfig()
        }
    }

    private func setPinForOutput(_ outputIndex: Int, pin: UInt8) {
        let outputName = visiblePinOutputs.first(where: { $0.id == outputIndex })?.name ?? "Output \(outputIndex + 1)"
        movePins([outputIndex: pin]) { routine in
            if routine.problems.isEmpty {
                statusMessage = routine.notes.first ?? "\(outputName) reassigned to GPIO \(pin)"
                statusIsError = false
            } else {
                statusMessage = routine.problems.joined(separator: ". ")
                statusIsError = true
            }
        }
    }

    private func resetToDefaults() {
        SettingsSaveCoordinator.shared.beginOutputEdit()
        var pins: [Int: UInt8] = [:]
        for output in visiblePinOutputs { pins[output.id] = output.defaultPin }
        movePins(pins, resetRight: true) { routine in
            if routine.problems.isEmpty {
                statusMessage = "All pins reset to defaults"
                statusIsError = false
            } else {
                statusMessage = "Could not reset every pin: " + routine.problems.joined(separator: ". ")
                statusIsError = true
            }
        }
    }

    /// Move output data pins (by slot) through the shared routine, which swaps
    /// pins through a free one and parks a PWM slot on S/PDIF while its pair moves.
    private func movePins(_ pins: [Int: UInt8], resetRight: Bool = false, done: @escaping (PinIOApply) -> Void) {
        guard vm.isDeviceConnected else {
            statusMessage = "Device not connected"
            statusIsError = true
            return
        }
        let vm = self.vm
        let current = vm.currentPinIOConfig()
        guard var outputPins = current.outputPins else { return }
        for (index, pin) in pins where index < outputPins.count { outputPins[index] = pin }
        var target = PinIOConfig()
        target.outputPins = outputPins
        if resetRight, let r = current.outputPinsR {
            target.outputPinsR = r.indices.map { $0 < OUTPUT_PIN_R_DEFAULTS.count ? OUTPUT_PIN_R_DEFAULTS[$0] : r[$0] }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let routine = vm.applyPinIO(current: current, target: target)
            for index in pins.keys {
                vm.fetchOutputPin(output: index)
                vm.fetchOutputPinR(slot: index)
                vm.fetchOutputSlotType(slot: index)
            }
            DispatchQueue.main.async { done(routine) }
        }
    }

    var body: some View {
        Group {
            if section == .outputs {
                outputsView
            } else {
                formContent
            }
        }
        .watchesPinMap(vm)
        .onAppear {
            if vm.isDeviceConnected {
                // Each read blocks until its transfer completes (up to a second
                // over Link), so keep them off main or the window - and every
                // MTKView sharing the main thread - stalls while the page opens.
                let pinOutputs = visiblePinOutputs.map(\.id)
                let slotCount = vm.numOutputSlots
                let inputSourceSupported = vm.inputSourceSupported
                DispatchQueue.global(qos: .userInitiated).async {
                    for output in pinOutputs {
                        vm.fetchOutputPin(output: output)
                    }
                    for slot in 0..<slotCount {
                        vm.fetchOutputSlotType(slot: slot)
                        vm.fetchOutputPinR(slot: slot)
                        vm.fetchPwmLevel(slot: slot)
                    }
                    vm.fetchI2SBckPin()
                    vm.fetchI2SClockPinMode()
                    vm.fetchMckEnable()
                    vm.fetchMckPin()
                    vm.fetchMckMultiplier()
                    vm.fetchSampleRate()
                    if inputSourceSupported {
                        vm.fetchSpdifInputConfig()
                        vm.fetchI2SInputConfig()
                    }
                    vm.fetchAdatConfig()
                    vm.fetchAdatInputConfig()
                }
            }
            if bluetoothDevice != nil { AppState.shared.wirelessSwitches.refresh() }
        }
        .onChange(of: bluetoothDevice) { _, device in
            if device != nil { AppState.shared.wirelessSwitches.refresh(discardingEdits: true) }
        }
        // The playout status reads differently once Bluetooth is or stops being the source.
        .onChange(of: vm.inputSource) { old, new in
            guard bluetoothDevice != nil, old == INPUT_SOURCE_BLUETOOTH || new == INPUT_SOURCE_BLUETOOTH else { return }
            AppState.shared.wirelessSwitches.refresh()
        }
    }

    /// The selected board while this page shows the app's own Bluetooth section; a change re-reads it.
    private var bluetoothDevice: String? {
        guard section == .spdif, bluetoothOverride == nil, BluetoothInputSection.isSupported(vm) else { return nil }
        return vm.selectedDevice?.serial ?? ""
    }

    // I2S Configuration / S/PDIF Input still use the standard grouped form.
    @ViewBuilder
    private var formContent: some View {
        Form {

            // MARK: I2S Clock
            // BCK / MCK pin selection and MCK enable / multiplier are
            // GPIO-mux concerns specific to the RP firmware.  STM32's SAI
            // peripheral drives fixed clock pins (PE2 MCLK, PE5 BCK, PE4
            // LRCLK) — there's nothing to assign — so we hide the whole
            // section there.
            if section == .i2s && !isSTM32 {
            Section {
                if wiredOnly(VC.CLOCK.I2S_BCK_PIN) { WiredOnlyCaption() }
                HStack {
                    Image(systemName: "waveform.path")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("BCK Pin")
                            .font(.body)
                        Text("LRCK: GPIO \(vm.i2sBckPin &+ 1) (BCK + 1)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        if let reason = vm.pinStateReason(vm.pinMap.snapshot.avail[.bck(0)],
                                                          whenBlocked: "The I2S outputs run on these pins. Switch them to S/PDIF to move the pair.") {
                            Text(reason)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    pinMenu(.bck(0), function: .i2sClock, index: 0, current: vm.i2sBckPin) { newPin in
                        SettingsSaveCoordinator.shared.beginOutputEdit()
                        DispatchQueue.global(qos: .userInitiated).async {
                            let status = vm.setI2SBckPin(newPin)
                            DispatchQueue.main.async {
                                switch status {
                                case PIN_CONFIG_SUCCESS:
                                    statusMessage = "BCK pin set to GPIO \(newPin), LRCLK = GPIO \(newPin &+ 1)"
                                        + storedPinNote(newPin, .i2sClock, 0)
                                    statusIsError = false
                                case PIN_CONFIG_OUTPUT_ACTIVE:
                                    statusMessage = "Switch the I2S outputs to S/PDIF before moving their clock pins"
                                    statusIsError = true
                                case PIN_CONFIG_PIN_IN_USE:
                                    let who = [newPin, newPin &+ 1].compactMap { p in owner(p, .i2sClock, 0).map { "GPIO \(p) is held by \($0)" } }
                                    statusMessage = who.isEmpty ? "GPIO \(newPin) or \(newPin &+ 1) is already in use" : who.joined(separator: "; ")
                                    statusIsError = true
                                default:
                                    statusMessage = "Failed to set BCK pin"
                                    statusIsError = true
                                }
                            }
                        }
                    }
                }

                // Clock-pin mode (unified/split) - clock_pins_spec.md.  Shared
                // uses the BCK pair above for both master and slave clocking;
                // Separate routes slave clocking to its own pair (below), so a
                // board can wire both roles at once.  Hidden on firmware that
                // predates the feature.
                if vm.i2sClockPinModeSupported {
                    HStack {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Clock Pins")
                                .font(.body)
                            Text("Unified: Master and Slave modes share pins.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text("Split: Separate pins for Master and Slave modes.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Picker("", selection: Binding(
                            get: { vm.i2sClockPinMode },
                            set: { setI2SClockPinMode($0) }
                        )) {
                            Text("Unified").tag(I2S_CLOCK_PIN_MODE_UNIFIED)
                            Text("Split").tag(I2S_CLOCK_PIN_MODE_SPLIT)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                        .disabled(wiredOnly(VC.CLOCK.I2S_CLOCK_PIN_MODE))
                    }

                    // Slave-pair BCK picker.  Editable only in SPLIT; shown as
                    // stored-but-inactive in UNIFIED (spec §7).  Candidates need
                    // both BCK and LRCLK (pin+1) free, and the current selection
                    // is always kept so the picker renders it.
                    HStack {
                        Image(systemName: "waveform.path.badge.plus")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Slave BCK Pin")
                                .font(.body)
                            Text(vm.i2sClockPinMode == I2S_CLOCK_PIN_MODE_SPLIT
                                 ? "LRCK: GPIO \(vm.i2sBckPinSlave &+ 1) (BCK + 1)"
                                 : "Stored but inactive while clock pins are shared.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        // A pair that clocks nothing stores any valid pin.
                        pinMenu(.bck(1), function: .i2sClock, index: 1, current: vm.i2sBckPinSlave) { setI2SSlaveBckPin($0) }
                    }
                }

                //Divider()

                Toggle(isOn: Binding(
                    get: { vm.mckEnabled },
                    set: { newVal in
                        SettingsSaveCoordinator.shared.beginOutputEdit()
                        DispatchQueue.global(qos: .userInitiated).async {
                            let status = vm.setMckEnable(newVal)
                            DispatchQueue.main.async {
                                if status == PIN_CONFIG_SUCCESS {
                                    statusMessage = "Master clock \(newVal ? "enabled" : "disabled")"
                                    statusIsError = false
                                } else if status == PIN_CONFIG_PIN_IN_USE, let who = owner(vm.mckPin, .mck) {
                                    statusMessage = "Can't enable the master clock: GPIO \(vm.mckPin) is held by \(who)"
                                    statusIsError = true
                                } else {
                                    statusMessage = "Failed to \(newVal ? "enable" : "disable") master clock"
                                    statusIsError = true
                                }
                            }
                        }
                    }
                )) {
                    HStack {
                        Image(systemName: "clock")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Master Clock (MCK)")
                            Text(vm.i2sSlaveActive
                                 ? "Forced off in I2S slave mode; a local MCK would be asynchronous to the external clocks. Kept and restored when leaving slave mode."
                                 : "Clock reference for external DACs")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if let warning = startWarning(.mck, function: .mck, pin: vm.mckPin) {
                                Label(warning, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                            }
                        }
                    }
                }
                .toggleStyle(.switch)
                .disabled(vm.i2sSlaveActive || wiredOnly(VC.CLOCK.MCK_ENABLE))

                HStack {
                    Image(systemName: "clock")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("MCK Pin")
                        if let reason = vm.pinStateReason(vm.pinMap.snapshot.avail[.mck],
                                                          whenBlocked: "Switch the master clock off to change its pin.") {
                            Text(reason)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    pinMenu(.mck, function: .mck, current: vm.mckPin, blocked: vm.i2sSlaveActive) { newPin in
                        SettingsSaveCoordinator.shared.beginOutputEdit()
                        DispatchQueue.global(qos: .userInitiated).async {
                            let status = vm.setMckPin(newPin)
                            DispatchQueue.main.async {
                                switch status {
                                case PIN_CONFIG_SUCCESS:
                                    statusMessage = "MCK pin set to GPIO \(newPin)" + storedPinNote(newPin, .mck)
                                    statusIsError = false
                                case PIN_CONFIG_OUTPUT_ACTIVE:
                                    statusMessage = "Disable MCK before changing its pin"
                                    statusIsError = true
                                case PIN_CONFIG_INVALID_PIN:
                                    statusMessage = "GPIO \(newPin) has no clock output"
                                    statusIsError = true
                                default:
                                    statusMessage = "Failed to set MCK pin"
                                    statusIsError = true
                                }
                            }
                        }
                    }
                }

                HStack {
                    Image(systemName: "multiply")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 16)
                    Text("MCK Multiplier")
                    Spacer()
                    Picker("", selection: Binding(
                        get: { vm.mckMultiplier },
                        set: { newVal in
                            SettingsSaveCoordinator.shared.beginOutputEdit()
                            DispatchQueue.global(qos: .userInitiated).async {
                                let status = vm.setMckMultiplier(newVal)
                                DispatchQueue.main.async {
                                    if status == PIN_CONFIG_SUCCESS {
                                        statusMessage = "MCK multiplier set to \(newVal)x"
                                        statusIsError = false
                                    } else {
                                        statusMessage = "Failed to set MCK multiplier"
                                        statusIsError = true
                                    }
                                }
                            }
                        }
                    )) {
                        Text("128x").tag(128)
                        Text("256x").tag(256)
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(mck256UnsupportedAtCurrentRate || vm.i2sSlaveActive || wiredOnly(VC.CLOCK.MCK_MULTIPLIER))
                }

                if mck256UnsupportedAtCurrentRate {
                    HStack {
                        Spacer()
                        Text("Locked to 128x at \(sampleRateLabel)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                // I2S input sample rate — DSPi is the rate authority in I2S
                // input mode, so the source (ADC) follows.  Lives here with the
                // other I2S clocking controls rather than on the input page.
                if vm.i2sInputSupported {
                    HStack {
                        Image(systemName: "metronome")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Input Sample Rate")
                                .font(.body)
                            // In the clock-slave role the external master owns the
                            // rate, so this selector only stores the master-mode
                            // preference; show the auto-detected rate read-only.
                            Text(vm.i2sSlaveActive
                                 ? "Rate used in master mode. In slave mode the external master sets the rate (detected: \(vm.i2sSlaveStatus.detectedRateString))."
                                 : "Rate for I2S input; DSPi drives the clocks, so the source must follow.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Picker("", selection: Binding(
                            get: { vm.i2sInputRateHz },
                            set: { newRate in
                                SettingsSaveCoordinator.shared.beginOutputEdit()
                                DispatchQueue.global(qos: .userInitiated).async {
                                    vm.setInputRate(newRate)
                                }
                            }
                        )) {
                            ForEach(I2S_INPUT_RATES_HZ, id: \.self) { hz in
                                Text("\(hz % 1000 == 0 ? "\(hz / 1000)" : String(format: "%.1f", Double(hz) / 1000)) kHz").tag(hz)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .disabled(vm.i2sSlaveActive)
                    }
                }

                statusRow
            }
            }

            // MARK: Inputs
            if section == .spdif && vm.inputSourceSupported {
                Section {
                    // Block switch.  While on, inputs 1..N hold their pins and are
                    // selectable whether or not one is playing; off holds none.
                    // Refused while a S/PDIF input is the source.
                    Toggle(isOn: Binding(
                        get: { vm.spdifRxEnabled },
                        set: { setSpdifBlockEnabled($0) }
                    )) {
                        HStack {
                            Image(systemName: "power")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Enable S/PDIF Input")
                                    .font(.body)
                                Text("While on, every input below holds its GPIO, so switching between sources never fails on a pin clash. Turn off to free the pins for other functions.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.switch)
                    .padding(.vertical, 4)

                    // Number of S/PDIF inputs in the block - 1..N, where N is
                    // the device's limit.  The inputs share one receiver.  Usable
                    // while the block is off; the count is remembered.
                    if vm.multiSpdifSupported {
                        HStack {
                            Image(systemName: "arrow.down.to.line")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Instances")
                                    .font(.body)
                                Text("\(vm.spdifRxCount) selectable input\(vm.spdifRxCount == 1 ? "" : "s") sharing one receiver")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Picker("", selection: Binding(
                                get: { vm.spdifRxCount },
                                set: { setSpdifInputCount($0) }
                            )) {
                                ForEach(1...max(1, vm.spdifInputCount), id: \.self) { count in
                                    Text("\(count)").tag(count)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .fixedSize()
                        }
                    }

                    // One GPIO pin row per counted input (1..N).  Rows appear/hide
                    // as the count selector above changes; while the block is off
                    // the pins are stored and hold nothing.
                    let shownCount = vm.multiSpdifSupported ? min(vm.spdifRxCount, vm.spdifInputCount) : 1
                    ForEach(Array(0..<shownCount), id: \.self) { idx in
                        spdifInputRow(index: idx)
                    }

                    // LG Sound Sync decodes the LG TV's TOSLINK (S/PDIF)
                    // signaling, so it lives within the S/PDIF Input section.
                    Toggle(isOn: Binding(
                        get: { vm.lgSoundSyncEnabled },
                        set: { en in
                            vm.lgSoundSyncEnabled = en
                            DispatchQueue.global(qos: .userInitiated).async {
                                vm.setLgSoundSyncEnabled(en)
                            }
                        }
                    )) {
                        HStack {
                            Image(systemName: "av.remote")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("LG Sound Sync")
                                    .font(.body)
                                Text("Decode the LG TV's TOSLINK volume + mute signaling and apply it as the host volume - TV remote becomes the volume control. Per-preset; saved with the active preset.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.switch)
                    .disabled(!vm.lgSoundSyncSupported)
                    .padding(.vertical, 4)

                    if !vm.lgSoundSyncSupported {
                        Text("Connected device firmware doesn't support LG Sound Sync. Update to firmware V8 or later.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    statusRow
                } header: {
                    Label("S/PDIF Input", systemImage: "arrow.down.to.line")
                }
            }

            // MARK: AC-3 / DTS Decoding
            if section == .spdif && vm.inputSourceSupported && vm.decodeConfigSupported {
                bitstreamDecodeSection
            }

            // MARK: I2S Input
            if section == .spdif && vm.i2sInputSupported {
                Section {
                    // Block switch.  On reserves the clock pair and the counted
                    // data pins whether or not I2S is selected; the clocks start
                    // only on selection.  Refused while I2S is the source.
                    Toggle(isOn: Binding(
                        get: { vm.i2sInputEnabled },
                        set: { setI2SBlockEnabled($0) }
                    )) {
                        HStack {
                            Image(systemName: "power")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Enable I2S Input")
                                    .font(.body)
                                Text("While on, the bit clock pair and the data pins below are reserved for the I2S input, so it can be selected without a pin clash. The clocks start only when I2S is the input source.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.switch)
                    .padding(.vertical, 4)

                    // Clock mode — MASTER (DSPi drives BCK/LRCLK, app picks the
                    // rate) or SLAVE (an external master drives the clocks and the
                    // rate is auto-detected).  Only meaningful while the input
                    // source is I2S; stored and applied at the next switch into
                    // I2S otherwise.  Hidden on firmware that predates the feature.
                    if vm.i2sClockModeSupported {
                        HStack {
                            Image(systemName: "clock.arrow.2.circlepath")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Clock Mode")
                                    .font(.body)
                                Text("Master: DSPi drives BCK/LRCLK. Slave: an external master drives the clocks and the rate is auto-detected.")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Picker("", selection: Binding(
                                get: { vm.i2sClockMode },
                                set: { newMode in
                                    guard newMode != vm.i2sClockMode else { return }
                                    let apply = {
                                        SettingsSaveCoordinator.shared.beginOutputEdit()
                                        DispatchQueue.global(qos: .userInitiated).async {
                                            vm.setI2SClockMode(newMode)
                                        }
                                    }
                                    // Switching the input clock role restarts the I2S
                                    // clocking, which can momentarily glitch a connected
                                    // I2S DAC.  Warn before doing so while any output slot
                                    // is driving an I2S DAC.
                                    if vm.anySlotIsI2S {
                                        let alert = NSAlert()
                                        alert.messageText = "Change I2S clock mode?"
                                        alert.informativeText = "One or more I2S outputs are active. Switching between Master and Slave modes may cause sustained loud noises to be emitted by the connected I2S DAC if wiring has not been adjusted."
                                        alert.alertStyle = .critical
                                        alert.addButton(withTitle: "Change Clock Mode")
                                        alert.addButton(withTitle: "Cancel")
                                        if alert.runModal() == .alertFirstButtonReturn {
                                            apply()
                                        }
                                    } else {
                                        apply()
                                    }
                                }
                            )) {
                                Text("Master").tag(I2S_CLOCK_MODE_MASTER)
                                Text("Slave").tag(I2S_CLOCK_MODE_SLAVE)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .fixedSize()
                            .disabled(wiredOnly(VC.CLOCK.I2S_CLOCK_MODE))
                            .help(wiredOnly(VC.CLOCK.I2S_CLOCK_MODE) ? DeviceLinkStatus.wiredOnlyHelp : "")
                        }

                        // Live lock indicator, shown while the device is actually
                        // running in the slave role (mode=slave AND source=I2S).
                        // ACQUIRING / RELOCKING / INACTIVE collapse to a single
                        // "waiting for external clock" reading with the raw
                        // measured rate as a diagnostic (spec §7).
                        if vm.i2sSlaveActive {
                            HStack {
                                Image(systemName: "dot.radiowaves.left.and.right")
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                                    .frame(width: 16)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Lock Status")
                                        .font(.body)
                                    Text(vm.i2sSlaveStatus.isLocked
                                         ? "Locked to external clock at \(vm.i2sSlaveStatus.detectedRateString)."
                                         : "Waiting for external clock (measured \(vm.i2sSlaveStatus.measuredHzString)).")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(vm.i2sSlaveStatus.stateColor)
                                        .frame(width: 6, height: 6)
                                    Text(vm.i2sSlaveStatus.stateString)
                                        .font(.body)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }

                    // Channel count — 1..4 stereo pairs.  Multichannel (>2) is
                    // RP2350-only; on a stereo-only part this shows a static "2".
                    HStack {
                        Image(systemName: "rectangle.split.3x1")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Channels")
                                .font(.body)
                            Text("\(vm.i2sActivePairs) stereo pair\(vm.i2sActivePairs == 1 ? "" : "s") of 24-bit audio, sample-aligned")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if vm.i2sMaxInputChannels <= 2 {
                            Text("2")
                                .font(.body.monospacedDigit())
                                .foregroundColor(.secondary)
                        } else {
                            Picker("", selection: Binding(
                                get: { vm.i2sInputChannels },
                                set: { setI2SChannelCount($0) }
                            )) {
                                ForEach(Array(stride(from: 2, through: vm.i2sMaxInputChannels, by: 2)), id: \.self) { count in
                                    Text("\(count)").tag(count)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .fixedSize()
                        }
                    }

                    // One data-pin picker per active stereo pair.  The parked pins
                    // of inactive pairs are editable too, so a channel-count raise
                    // refused for a clash can be fixed before retrying.
                    ForEach(Array(0..<vm.i2sActivePairs), id: \.self) { pair in
                        i2sDataPinRow(pair: pair)
                    }
                    if vm.i2sMaxPairs > vm.i2sActivePairs {
                        DisclosureGroup {
                            ForEach(Array(vm.i2sActivePairs..<vm.i2sMaxPairs), id: \.self) { pair in
                                i2sDataPinRow(pair: pair)
                            }
                        } label: {
                            Text("Unused pairs")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Label("I2S Input", systemImage: "waveform.path")
                } footer: {
                    Text(vm.i2sMaxPairs > 1
                         ? "Wire one ADC serial-data line per stereo pair to the GPIOs above; the shared bit clock and sample rate live in I2S Configuration. DSPi is the clock master and the pairs are sample-aligned. Save a preset to keep this wiring."
                         : "Wire the ADC's serial-data line to the GPIO above. The bit clock and sample rate live in I2S Configuration; DSPi is the clock master, so the source must follow.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            // MARK: ADAT Input
            if section == .spdif && vm.adatInputSupported {
                Section {
                    // Enable toggle.  There is no free default GPIO, so a data
                    // pin must be assigned first; the firmware rejects an enable
                    // with no pin (INVALID_PIN).  Disabling is refused while ADAT
                    // is the active source - switch away first.
                    Toggle(isOn: Binding(
                        get: { vm.adatInputEnabled },
                        set: { en in
                            SettingsSaveCoordinator.shared.beginOutputEdit()
                            let pin = vm.adatInputPin
                            DispatchQueue.global(qos: .userInitiated).async {
                                let status = vm.setAdatInputEnable(en)
                                DispatchQueue.main.async {
                                    handleAdatInputStatus(status, label: en ? "enabled" : "disabled",
                                                          gpio: pin == ADAT_INPUT_PIN_UNSET ? nil : pin)
                                }
                            }
                        }
                    )) {
                        HStack {
                            Image(systemName: "fibrechannel")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Enable ADAT Input")
                                    .font(.body)
                                Text("Receive 8 channels of 24-bit audio (44.1/48 kHz) from one TOSLINK optical input into input channels 1-8. Assign a data pin below, then select ADAT as the input source.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                if let warning = startWarning(.adatRx, function: .adatRx, pin: vm.adatInputPin == ADAT_INPUT_PIN_UNSET ? nil : vm.adatInputPin) {
                                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundColor(.orange)
                                }
                            }
                        }
                    }
                    .toggleStyle(.switch)
                    // Can't turn on without a pin; can always turn off.
                    .disabled(!vm.adatInputEnabled && vm.adatInputPin == ADAT_INPUT_PIN_UNSET)
                    .padding(.vertical, 4)

                    // Serial Data (RX) GPIO — no default; may equal the ADAT
                    // output pin for a zero-hardware loopback self-test.  May be
                    // changed while ADAT is live (the firmware re-routes under a
                    // brief muted restart).
                    HStack {
                        Image(systemName: "cable.connector")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Serial Data")
                                .font(.body)
                            Text("GPIO receiving the ADAT optical input. No default - assign a spare pin (it may match the ADAT output pin for a loopback self-test).")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        pinMenu(.adatRx, function: .adatRx,
                                current: vm.adatInputPin == ADAT_INPUT_PIN_UNSET ? nil : vm.adatInputPin) { newPin in
                            SettingsSaveCoordinator.shared.beginOutputEdit()
                            DispatchQueue.global(qos: .userInitiated).async {
                                let status = vm.setAdatInputPin(newPin)
                                DispatchQueue.main.async {
                                    handleAdatInputStatus(status, label: "pin", gpio: newPin)
                                }
                            }
                        }
                    }

                    // Clock mode — MASTER (DSPi owns the rate, the returning
                    // stream is already in its clock domain) or SLAVE (external
                    // gear owns the clock and the rate is auto-detected).  Applied
                    // at the next switch into ADAT when it isn't the live source.
                    HStack {
                        Image(systemName: "clock.arrow.2.circlepath")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Clock Mode")
                                .font(.body)
                            Text("Master: DSPi owns the sample rate (set in I2S Configuration) and the source syncs to the ADAT output. Slave: an external master owns the clock and the rate is auto-detected.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Picker("", selection: Binding(
                            get: { vm.adatInputClockMode },
                            set: { newMode in
                                guard newMode != vm.adatInputClockMode else { return }
                                SettingsSaveCoordinator.shared.beginOutputEdit()
                                DispatchQueue.global(qos: .userInitiated).async {
                                    let status = vm.setAdatInputClockMode(newMode)
                                    DispatchQueue.main.async {
                                        handleAdatInputStatus(status, label: "clock mode", gpio: nil)
                                    }
                                }
                            }
                        )) {
                            Text("Master").tag(ADAT_INPUT_CLOCK_MODE_MASTER)
                            Text("Slave").tag(ADAT_INPUT_CLOCK_MODE_SLAVE)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }

                    // Free-running clock warning.  In master mode the outboard
                    // ADC slaves to DSPi's ADAT output clock (wire out->box in,
                    // box out->data pin).  With the ADAT output disabled there is
                    // no clock for it to lock to, so it free-runs at its own rate,
                    // asynchronous to DSPi - the sample-rate slip produces
                    // periodic clicks and pops.  The ADAT output lives on the
                    // Outputs page, so the fix is offered inline here rather than
                    // sending the user hunting for it.
                    if vm.adatInputEnabled
                        && vm.adatInputClockMode == ADAT_INPUT_CLOCK_MODE_MASTER
                        && !vm.adatEnabled {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.orange)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Clock is free-running")
                                        .font(.callout.weight(.semibold))
                                    Text("Master mode uses the ADAT output to clock the outboard device but the ADAT output is off. The source runs on its own clock, asynchronous to DSPi, so you will hear periodic disturbances.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                HStack(spacing: 8) {
                                    Button {
                                        SettingsSaveCoordinator.shared.beginOutputEdit()
                                        let pin = vm.adatPin
                                        DispatchQueue.global(qos: .userInitiated).async {
                                            let status = vm.setAdatEnable(true)
                                            DispatchQueue.main.async {
                                                handleAdatStatus(status, label: "enabled", gpio: pin)
                                            }
                                        }
                                    } label: {
                                        Text("Enable ADAT Output")
                                    }
                                    .controlSize(.small)
                                    .buttonStyle(.borderedProminent)
                                    .tint(.orange)
                                    .disabled(!vm.isDeviceConnected)

                                    Text("or switch to Slave mode above")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.orange.opacity(0.10))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.orange.opacity(0.28), lineWidth: 0.5)
                        )
                        .padding(.vertical, 2)
                    }

                    // Live lock indicator, shown while ADAT is the active source.
                    // The receiver locks in both clock modes (master decodes the
                    // returning stream), so this appears whenever ADAT is selected.
                    if vm.adatInputActive {
                        HStack {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Lock Status")
                                    .font(.body)
                                Text(vm.adatInputStatus.isLocked
                                     ? "Locked and decoding at \(vm.adatInputStatus.detectedRateString)."
                                     : (vm.adatInputSlaveActive
                                        ? "Waiting for external clock (measured \(vm.adatInputStatus.measuredHzString))."
                                        : "Waiting for a valid ADAT signal on the data pin."))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(vm.adatInputStatus.stateColor)
                                    .frame(width: 6, height: 6)
                                Text(vm.adatInputStatus.stateString)
                                    .font(.body)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                } header: {
                    Label("ADAT Input", systemImage: "fibrechannel")
                } footer: {
                    Text("Pairs with an outboard ADC (for example a Behringer ADA8200) to turn DSPi into an analog-in processor. In master mode, wire DSPi's ADAT output to the box's ADAT input and the box's ADAT output back to the data pin here. The 8 channels arrive as input channels 1-8 with full per-input EQ and metering. Save a preset to keep this wiring.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            // MARK: Bluetooth Input
            if section == .spdif, let bluetoothSection { bluetoothSection }

            // MARK: Source Names
            if section == .spdif && vm.inputSourceNamesSupported {
                Section {
                    // Not `id: \.self`: a bare source number collides with the
                    // S/PDIF and I2S pin rows' 0-based ids in this Form, and
                    // focusing USB's field (source 0) scrolled to "S/PDIF 1".
                    ForEach(vm.allInputSources.map(InputSourceNameRow.ID.init)) { row in
                        InputSourceNameRow(source: row.source)
                    }
                } header: {
                    Label("Source Names", systemImage: "tag")
                } footer: {
                    Text("Shown in the sidebar, on the front panel and on every connected computer. An empty name uses the built-in one.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Outputs page (custom full-width cards)

    private var outputsView: some View {
        Form {
            Section {
                ForEach(visiblePinOutputs) { output in
                    outputRow(output)
                }
            } header: {
                Label("Slots", systemImage: "square.grid.2x2")
            } footer: {
                if !isSTM32 && vm.anySlotIsPWM {
                    Text("A PWM output uses two GPIO pins that sit next to each other, one for each channel. The pin menu lists them as left / right, so \"GPIO 8/9\" puts the left channel on GPIO 8 and the right channel on GPIO 9. PWM needs an output latency of 3 ms or more. Low quality suits subwoofers. Medium and High give lower noise and distortion and use more CPU.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // ADAT bulk output (RP2350 only) — streams all 8 output channels as
            // one optical ADAT lightpipe on a spare GPIO, alongside the
            // S/PDIF, I2S and PWM slots.  Enable + data pin are part of the IO
            // block governed by the output-config persistence mode.
            if vm.adatSupported {
                Section {
                    Toggle(isOn: Binding(
                        get: { vm.adatEnabled },
                        set: { en in
                            SettingsSaveCoordinator.shared.beginOutputEdit()
                            let pin = vm.adatPin
                            DispatchQueue.global(qos: .userInitiated).async {
                                let status = vm.setAdatEnable(en)
                                DispatchQueue.main.async {
                                    handleAdatStatus(status, label: en ? "enabled" : "disabled", gpio: pin)
                                }
                            }
                        }
                    )) {
                        HStack {
                            Image(systemName: "fibrechannel")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Enable ADAT")
                                    .font(.body)
                                Text("Stream all 8 output channels as one optical ADAT lightpipe (44.1/48 kHz, 24-bit). Runs alongside the existing outputs; drive a TOSLINK transmitter from the data pin.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                if let warning = startWarning(.adatTx, function: .adatTx, pin: vm.adatPin) {
                                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundColor(.orange)
                                }
                            }
                        }
                    }
                    .toggleStyle(.switch)
                    .padding(.vertical, 4)

                    // Data GPIO — may be changed while enabled (the firmware
                    // re-routes under a brief muted restart).
                    HStack {
                        Image(systemName: "cable.connector")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Serial Data")
                                .font(.body)
                            Text("GPIO driving the ADAT optical output. Default GPIO \(ADAT_PIN_DEFAULT).")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        pinMenu(.adatTx, function: .adatTx, current: vm.adatPin) { newPin in
                            SettingsSaveCoordinator.shared.beginOutputEdit()
                            DispatchQueue.global(qos: .userInitiated).async {
                                let status = vm.setAdatPin(newPin)
                                DispatchQueue.main.async {
                                    handleAdatStatus(status, label: "pin", gpio: newPin)
                                }
                            }
                        }
                    }
                } header: {
                    Label("Bulk Output", systemImage: "fibrechannel")
                }
            }

            // Status feedback + reset, with the persistence notice below it.
            Section {
                if !isSTM32 || statusMessage != nil {
                    HStack(spacing: 8) {
                        statusRow
                        Spacer(minLength: 0)
                        if !isSTM32 {
                            let pinsLocked = !vm.isDeviceConnected || wiredOnly(VC.OUTPUT.PIN)
                            Button("Reset Pins") {
                                resetToDefaults()
                            }
                            .buttonStyle(.plain)
                            .foregroundColor(pinsLocked ? .secondary.opacity(0.5) : .accentColor)
                            .disabled(pinsLocked)
                            .help(wiredOnly(VC.OUTPUT.PIN) ? DeviceLinkStatus.wiredOnlyHelp : "")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Shared row layout used by both the Outputs and Inputs pages: a channel
    /// color dot + label (+ optional "Default" capsule) on the left, and the
    /// format + GPIO dropdowns on the right. The values (S/PDIF, GPIO 6, …) are
    /// self-describing, so no "Type"/"Pin" labels are needed.
    @ViewBuilder
    private func assignmentRow<T: View, P: View>(
        color: Color,
        title: String,
        isDefault: Bool,
        @ViewBuilder type: () -> T,
        @ViewBuilder pin: () -> P
    ) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)

            // Fixed width so the "Default" capsule lines up across rows.
            Text(title)
                .frame(width: 56, alignment: .leading)
            if isDefault {
                Text("Default")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
            }

            Spacer(minLength: 8)

            type()
            pin()
        }
    }

    @ViewBuilder
    private func outputRow(_ output: PinOutput) -> some View {
        let slot = output.id
        let title = "OUT \(slot * 2 + 1)/\(slot * 2 + 2)"
        let isPWM = vm.outputSlotTypes[slot] == OUTPUT_TYPE_PWM

        // "Default" when both type and pin match factory defaults. STM32 has
        // no assignable pins, so that dimension counts as default there.
        let typeIsDefault = vm.outputSlotTypes[slot] == OUTPUT_TYPE_SPDIF
        let pinIsDefault = isSTM32 || vm.outputPins[slot] == output.defaultPin
        let isDefault = typeIsDefault && pinIsDefault

        assignmentRow(color: output.color, title: title, isDefault: isDefault) {
            // PWM's correction level is an attribute of the type, so it sits
            // beside it on the same line rather than on a row of its own.
            if isPWM && !isSTM32 {
                pwmLevelMenu(output)
            }
            typeControl(output)
        } pin: {
            if !isSTM32 {
                pinControl(output)
            }
        }
    }

    /// A PWM slot's correction level: a quiet borderless menu, so the row's
    /// primary controls (type and pins) keep the visual weight.
    private func pwmLevelMenu(_ output: PinOutput) -> some View {
        let slot = output.id
        let level = vm.pwmLevels[slot]
        return Menu {
            Picker("", selection: Binding(
                get: { vm.pwmLevels[slot] },
                set: { level in
                    SettingsSaveCoordinator.shared.beginOutputEdit()
                    DispatchQueue.global(qos: .userInitiated).async { vm.setPwmLevel(slot: slot, level: level) }
                    statusMessage = "\(output.name) PWM Quality set to \(Self.pwmLevelName(level))"
                    statusIsError = false
                }
            )) {
                Text("Low").tag(PWM_LEVEL_LOW)
                Text("Medium").tag(PWM_LEVEL_MEDIUM)
                Text("High").tag(PWM_LEVEL_HIGH)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text("\(Self.pwmLevelName(level)) Quality")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .foregroundStyle(.secondary)
        .fixedSize()
        .help("PWM quality. Higher levels lower in-band noise and distortion at more CPU cost.")
    }

    private static func pwmLevelName(_ level: UInt8) -> String {
        switch level {
        case PWM_LEVEL_LOW: return "Low"
        case PWM_LEVEL_MEDIUM: return "Medium"
        default: return "High"
        }
    }

    /// Set a PWM slot's left pin in one SET: the device checks the pair as a unit
    /// and moves the right pin to the new pin's partner when the pair would break.
    private func setPwmLeftPin(_ output: PinOutput, pin: UInt8) {
        let slot = output.id
        SettingsSaveCoordinator.shared.beginOutputEdit()
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setOutputPin(output: slot, pin: pin)
            let conflict = status == PIN_CONFIG_PIN_IN_USE
                ? vm.describePinConflict(for: .pwmOut, index: slot, pins: [pin, pin ^ 1]) : nil
            if status != PIN_CONFIG_SUCCESS {
                vm.fetchOutputPin(output: slot)
                vm.fetchOutputPinR(slot: slot)
            }
            DispatchQueue.main.async {
                switch status {
                case PIN_CONFIG_SUCCESS:
                    statusMessage = "\(output.name) PWM pins set to GPIO \(pin)/\(pin ^ 1)"
                    statusIsError = false
                case PIN_CONFIG_PIN_IN_USE:
                    statusMessage = "Can't move \(output.name) to GPIO \(pin): " + (conflict ?? "its PWM pair is in use")
                    statusIsError = true
                case PIN_CONFIG_INVALID_PIN:
                    statusMessage = "GPIO \(pin) has no free PWM partner for \(output.name)"
                    statusIsError = true
                case PIN_CONFIG_WIRED_ONLY:
                    statusMessage = "\(output.name) pins not changed. \(DeviceLinkStatus.wiredOnlyHelp)"
                    statusIsError = true
                case 0xFF:
                    statusMessage = "\(output.name) pins not changed: the device did not answer"
                    statusIsError = true
                default:
                    statusMessage = "Failed to set \(output.name) pin"
                    statusIsError = true
                }
            }
        }
    }

    /// AC-3 / DTS decode settings and the live stream badge (firmware
    /// ac3_decoding_spec.md section 7).  The settings follow output_config_mode
    /// like the output limiter, so an edit marks the output configuration dirty
    /// in independent mode.  RP2040 only detects and mutes, so it shows the
    /// status alone.
    private var bitstreamDecodeSection: some View {
        let status = vm.bitstreamStatus
        let config = vm.decodeConfig
        let capable = vm.bitstreamDecodeCapable
        func update(_ change: (inout DecodeConfig) -> Void) {
            var c = vm.decodeConfig
            change(&c)
            guard c != vm.decodeConfig else { return }
            SettingsSaveCoordinator.shared.beginOutputEdit()
            vm.setDecodeConfig(c)
        }
        return Section {
            HStack {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Stream")
                        .font(.body)
                    Text(bitstreamStatusDetail(status, capable: capable))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                HStack(spacing: 4) {
                    Circle()
                        .fill(status.isDecoding ? Color.green : (status.muted ? Color.orange : Color.gray))
                        .frame(width: 6, height: 6)
                    Text(status.badge)
                        .font(.body)
                        .foregroundColor(.secondary)
                }
            }

            if capable {
                Toggle(isOn: Binding(
                    get: { config.enabled },
                    set: { en in update { $0.enabled = en } }
                )) {
                    HStack {
                        Image(systemName: "power")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Decode AC-3 and DTS")
                                .font(.body)
                            Text("Decodes AC-3 and DTS to six channels: L, R, C, LFE, Ls, Rs. When off, these streams are muted.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .toggleStyle(.switch)
                .padding(.vertical, 4)

                HStack {
                    Image(systemName: "dial.low")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Dynamic Range Control")
                            .font(.body)
                        Text("AC-3 only. Applies the stream's built-in compression. Off keeps full dynamic range.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Picker("", selection: Binding(
                        get: { config.drcMode },
                        set: { mode in update { $0.drcMode = mode } }
                    )) {
                        Text("Off").tag(DECODE_DRC_OFF)
                        Text("Half").tag(DECODE_DRC_HALF)
                        Text("Full").tag(DECODE_DRC_FULL)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                .disabled(!config.enabled)

                HStack {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Dialogue Normalisation")
                            .font(.body)
                        Text("Apply levels dialogue across programmes, like an AV receiver. Ignore plays the stream as coded.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Picker("", selection: Binding(
                        get: { config.dialnormMode },
                        set: { mode in update { $0.dialnormMode = mode } }
                    )) {
                        Text("Ignore").tag(DECODE_DIALNORM_IGNORE)
                        Text("Apply").tag(DECODE_DIALNORM_APPLY)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                .disabled(!config.enabled)
            }
        } header: {
            Label("AC-3 / DTS Decoding", systemImage: "hifispeaker.2")
        } footer: {
            Text(capable
                 ? "Decoding adds a delay inherent to each format: 32 ms for AC-3 and 16 ms for DTS. Output latency below 4 ms runs as 4 ms while decoding."
                 : "This device detects AC-3 and DTS on the S/PDIF input and mutes them so they never play as noise. Decoding needs an RP2350 device.")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .onAppear {
            let vm = self.vm
            DispatchQueue.global(qos: .userInitiated).async { vm.fetchBitstreamStatus() }
        }
    }

    /// The caption under the stream badge: what is decoding, or why it is silent.
    private func bitstreamStatusDetail(_ status: SpdifBitstreamStatus, capable: Bool) -> String {
        if status.isDecoding {
            var text = "Decoding \(status.codecName)"
            if let layout = status.layoutString { text += " \(layout)" }
            text += " into inputs 1-6."
            if vm.decodeConfig.dialnormMode == DECODE_DIALNORM_APPLY && status.dialnorm > 0 {
                let db = status.format == SPDIF_FORMAT_AC3 ? 31 - Int(status.dialnorm) : Int(status.dialnorm)
                if db > 0 { text += " Dialogue normalisation: -\(db) dB." }
            }
            return text
        }
        if let reason = status.muteReason(decodeEnabled: vm.decodeConfig.enabled, canDecode: capable) {
            return reason
        }
        if !vm.spdifRxEnabled { return "The S/PDIF input is switched off." }
        return "No encoded stream on the S/PDIF input."
    }

    /// The single S/PDIF input row — same style as an output row (color dot,
    /// "IN 1/2", S/PDIF-only type, assignable RX GPIO).
    /// One GPIO pin row of the S/PDIF Input section: title/description + pin
    /// picker.  Which rows are shown is driven by the count selector above
    /// (mirroring the I2S "Serial Data" per-pair rows).
    @ViewBuilder
    private func spdifInputRow(index: Int) -> some View {
        let multi = vm.multiSpdifSupported
        let title = multi ? "S/PDIF \(index + 1)" : "SPDIF RX"
        HStack {
            Image(systemName: "cable.connector")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.body)
                Text(multi
                     ? "GPIO pin for S/PDIF input \(index + 1) (TOSLINK RX module or comparator)."
                     : "GPIO pin for incoming S/PDIF signal from a TOSLINK RX module or comparator.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                if let warning = startWarning(.spdifRx(index), function: .spdifRx, index: index, pin: vm.spdifPin(index: index)) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }
            Spacer()
            spdifPinPicker(index: index)
        }
    }

    /// GPIO pin picker for a S/PDIF input index, with inline status feedback.
    @ViewBuilder
    private func spdifPinPicker(index: Int) -> some View {
        pinMenu(.spdifRx(index), function: .spdifRx, index: index, current: vm.spdifPin(index: index)) { newPin in
            SettingsSaveCoordinator.shared.beginOutputEdit()
            DispatchQueue.global(qos: .userInitiated).async {
                let status = vm.setSpdifRxPin(index: index, newPin)
                DispatchQueue.main.async {
                    switch status {
                    case PIN_CONFIG_SUCCESS:
                        let off = !vm.spdifInputEnabled(index: index)
                        statusMessage = "S/PDIF \(index + 1) RX pin set to GPIO \(newPin)"
                            + (off ? storedPinNote(newPin, .spdifRx, index) : "")
                        statusIsError = false
                    case PIN_CONFIG_PIN_IN_USE:
                        if let owner = owner(newPin, .spdifRx, index) {
                            statusMessage = "GPIO \(newPin) is already assigned to \(owner)"
                        } else {
                            statusMessage = "GPIO \(newPin) is already in use"
                        }
                        statusIsError = true
                        vm.fetchSpdifRxPin(index: index)
                    case PIN_CONFIG_INVALID_PIN:
                        statusMessage = "GPIO \(newPin) is not available on this platform"
                        statusIsError = true
                        vm.fetchSpdifRxPin(index: index)
                    default:
                        statusMessage = "Failed to set S/PDIF \(index + 1) RX pin"
                        statusIsError = true
                        vm.fetchSpdifRxPin(index: index)
                    }
                }
            }
        }
    }

    /// Set the S/PDIF block count (1..N) in one SET.  A raise while the block
    /// is on claims every new input's pin as one unit; a cut below the input
    /// that is playing is refused.  While the block is off it is a plain store.
    private func setSpdifInputCount(_ target: Int) {
        guard target != vm.spdifRxCount else { return }
        let from = vm.spdifRxCount
        let blockOn = vm.spdifRxEnabled
        SettingsSaveCoordinator.shared.beginOutputEdit()
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setSpdifRxCount(target)
            let conflict = status == PIN_CONFIG_PIN_IN_USE && blockOn && target > from
                ? spdifClaimConflicts(from..<target) : nil
            DispatchQueue.main.async {
                handleInputBlockStatus(status, done: "S/PDIF inputs set to \(target)",
                                       what: "S/PDIF \(target > from ? "inputs \(from + 1)-\(target)" : "input count")",
                                       source: "S/PDIF \(target + 1) or above", conflict: conflict)
                vm.fetchSpdifInputConfig()
            }
        }
    }

    /// Switch the S/PDIF input block.  On claims inputs 1..count as one unit.
    private func setSpdifBlockEnabled(_ on: Bool) {
        guard on != vm.spdifRxEnabled else { return }
        let count = vm.spdifRxCount
        SettingsSaveCoordinator.shared.beginOutputEdit()
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setSpdifRxEnable(on)
            let conflict = status == PIN_CONFIG_PIN_IN_USE && on ? spdifClaimConflicts(0..<count) : nil
            DispatchQueue.main.async {
                handleInputBlockStatus(status, done: "S/PDIF input \(on ? "enabled" : "disabled")",
                                       what: "the S/PDIF input", source: "S/PDIF", conflict: conflict)
                vm.fetchSpdifInputConfig()
            }
        }
    }

    /// Switch the I2S input block.  On reserves the clock pair (when no I2S
    /// output already runs it) and the counted data pins as one unit.
    private func setI2SBlockEnabled(_ on: Bool) {
        guard on != vm.i2sInputEnabled else { return }
        let pins = (vm.anySlotIsI2S ? [] : vm.activeI2SClockPins) + Array(vm.i2sRxPins.prefix(vm.i2sActivePairs))
        SettingsSaveCoordinator.shared.beginOutputEdit()
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.setI2SInputEnable(on)
            let conflict = status == PIN_CONFIG_PIN_IN_USE && on
                ? vm.describePinConflict(for: .i2sRx, pins: pins) : nil
            DispatchQueue.main.async {
                handleInputBlockStatus(status, done: "I2S input \(on ? "enabled" : "disabled")",
                                       what: "the I2S input", source: "I2S", conflict: conflict)
                vm.fetchI2SInputEnable()
            }
        }
    }

    /// Who holds the pins of S/PDIF inputs in `range`, or two of them sharing a
    /// pin (the device checks them as one unit).  Off the main thread.
    private func spdifClaimConflicts(_ range: Range<Int>) -> String? {
        let pins = DispatchQueue.main.sync { range.map { vm.spdifPin(index: $0) } }
        var parts: [String] = []
        for (n, i) in range.enumerated() {
            if let dup = range.prefix(n).firstIndex(where: { pins[$0 - range.lowerBound] == pins[n] }) {
                parts.append("GPIO \(pins[n]) is set on both S/PDIF \(dup + 1) and \(i + 1)")
            }
        }
        if let who = vm.describePinConflict(for: .spdifRx, pins: pins) { parts.insert(who, at: 0) }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// Status row text for an input block switch or count SET.  The device
    /// changed nothing on a refusal; the caller resyncs.
    private func handleInputBlockStatus(_ status: UInt8, done: String, what: String, source: String,
                                        conflict: String?) {
        switch status {
        case PIN_CONFIG_SUCCESS:
            statusMessage = done
            statusIsError = false
        case PIN_CONFIG_PIN_IN_USE, PIN_CONFIG_INVALID_PIN:
            statusMessage = "Can't enable \(what): " + (conflict ?? "a pin it needs is in use or invalid")
            statusIsError = true
        case PIN_CONFIG_OUTPUT_ACTIVE:
            statusMessage = "Switch the input source away from \(source) first"
            statusIsError = true
        case PIN_CONFIG_INVALID_PARAM:
            statusMessage = "The device doesn't support that value"
            statusIsError = true
        default:
            statusMessage = "Failed to change \(what)"
            statusIsError = true
        }
    }

    @ViewBuilder
    private func typeControl(_ output: PinOutput) -> some View {
        Picker("", selection: outputTypeBinding(output)) {
            Text("S/PDIF").tag(OUTPUT_TYPE_SPDIF)
            if i2sAllowedFor(slot: output.id) {
                Text("I2S").tag(OUTPUT_TYPE_I2S)
            }
            if !isSTM32 && vm.firmwareSupportsPWM {
                Text("PWM").tag(OUTPUT_TYPE_PWM)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
    }

    @ViewBuilder
    private func pinControl(_ output: PinOutput) -> some View {
        // Slots always hold their pin.  A PWM slot's pin is its left pin, chosen
        // from the pair query and moved in one SET with its partner.
        let slot = output.id
        let isPWM = vm.outputSlotTypes[slot] == OUTPUT_TYPE_PWM
        let avail = vm.pinMap.snapshot.avail[isPWM ? .pwm(slot) : .output(slot)]
        let choices = vm.pinChoices(avail, mode: .claim, function: isPWM ? .pwmOut : .output, index: slot,
                                    current: vm.outputPins[slot])
        // A PWM pair is one choice: the left pin's slice partner (pin ^ 1) is
        // the only legal right pin, and a left-pin SET moves it there, so the
        // menu lists pairs. The face shows the device's actual right pin.
        let right = vm.outputPinsR[slot]
        return PinPopUpButton(choices: choices, selection: vm.outputPins[slot],
                              enabled: vm.pinEditUnavailableReason(isPWM ? .pwmOut : .output) == nil,
                              faceTitle: isPWM ? { "GPIO \($0)/\(right)" } : nil,
                              rowTitle: isPWM ? { "GPIO \($0)/\($0 ^ 1)" } : nil) { pin in
            if isPWM {
                setPwmLeftPin(output, pin: pin)
            } else {
                SettingsSaveCoordinator.shared.beginOutputEdit()
                setPinForOutput(slot, pin: pin)
            }
        }
        .help(vm.pinEditUnavailableReason(isPWM ? .pwmOut : .output) ?? (isPWM ? "Left channel pin / right channel pin." : ""))
        // Fixed width sized for the longest label ("GPIO 28/29") so every pin
        // selector is the same width, right-aligned to the row edge.
        .frame(width: 112, alignment: .trailing)
    }

    private func outputTypeBinding(_ output: PinOutput) -> Binding<UInt8> {
        Binding(
            get: { vm.outputSlotTypes[output.id] },
            set: { newType in
                SettingsSaveCoordinator.shared.beginOutputEdit()
                let slotID = output.id
                DispatchQueue.global(qos: .userInitiated).async {
                    let status = vm.setOutputSlotType(slot: slotID, type: newType)
                    // Starting the clocks or a PWM pair is pin-checked: name who holds the pins.
                    var conflict: String?
                    if status == PIN_CONFIG_PIN_IN_USE && newType == OUTPUT_TYPE_PWM {
                        let pins = DispatchQueue.main.sync { [vm.outputPins[slotID], vm.outputPinsR[slotID]] }
                        conflict = vm.describePinConflict(for: .pwmOut, index: slotID, pins: pins)
                    } else if status == PIN_CONFIG_PIN_IN_USE {
                        let slave = vm.i2sClockPinMode == I2S_CLOCK_PIN_MODE_SPLIT && vm.i2sClockMode == I2S_CLOCK_MODE_SLAVE
                        let bck = slave ? vm.i2sBckPinSlave : vm.i2sBckPin
                        conflict = vm.describePinConflict(for: .i2sClock, index: slave ? 1 : 0, pins: [bck, bck &+ 1])
                    }
                    // STM32 firmware coerces dependent I2S slots down to S/PDIF
                    // when their parent goes S/PDIF; refetch so the UI reflects it.
                    if status == PIN_CONFIG_SUCCESS && self.isSTM32 {
                        for s in 0..<vm.numOutputSlots {
                            vm.fetchOutputSlotType(slot: s)
                        }
                    }
                    if status != PIN_CONFIG_SUCCESS { vm.fetchOutputSlotType(slot: slotID) }
                    DispatchQueue.main.async {
                        let pwm = newType == OUTPUT_TYPE_PWM
                        switch status {
                        case PIN_CONFIG_SUCCESS:
                            statusMessage = "\(output.name) set to \(MatrixOutput.outputTypeName(newType))"
                            statusIsError = false
                        case PIN_CONFIG_PIN_IN_USE where pwm:
                            statusMessage = "Can't switch \(output.name) to PWM: " + (conflict ?? "its pin pair is in use or on a PWM slice the device reserves")
                                + ". Move its pin to a free pair first."
                            statusIsError = true
                        case PIN_CONFIG_PIN_IN_USE:
                            statusMessage = "Can't switch \(output.name) to I2S: " + (conflict ?? "its clock pins are in use")
                            statusIsError = true
                        case PIN_CONFIG_INVALID_PIN where pwm:
                            statusMessage = "Can't switch \(output.name) to PWM: its two pins are not one PWM slice"
                            statusIsError = true
                        case PIN_CONFIG_OUTPUT_ACTIVE where pwm:
                            statusMessage = "Can't switch \(output.name) to PWM: set the output latency to 3 ms or more in Settings first, at a sample rate PWM supports"
                            statusIsError = true
                        default:
                            statusMessage = "Failed to change \(output.name) type"
                            statusIsError = true
                        }
                    }
                }
            }
        )
    }

}

// MARK: - Matrix Mixer Window Controller
class MatrixMixerWindowController: NSObject, ObservableObject {
    private var window: NSWindow?
    @Published var isVisible: Bool = false
    /// Observes the state that changes the matrix source-row count so the fixed-
    /// size (stereo) window can shrink-to-fit when the row count drops.
    private var rowCountCancellable: AnyCancellable?
    /// Keeps the tour's card panel beside this window while a step is hosted
    /// here.  Separate from the row-count subscription because it answers a
    /// different question and outlives none of the same state.
    private var tourCancellable: AnyCancellable?

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        if window == nil {
            let mixerView = MatrixMixerView(vm: AppState.shared.viewModel)
                .onboardingHint("matrix-mixer")
                // The basics tour walks through this window rather than
                // describing it from the console, so it carries its own copy of
                // the overlay.  It draws nothing unless the step on screen
                // belongs here.
                .basicsTour(OnboardingCoordinator.shared, host: .matrixMixer)
            let hostingView = NSHostingView(rootView: mixerView)
            hostingView.setFrameSize(hostingView.fittingSize)

            window = NSWindow(
                contentRect: NSRect(origin: .zero, size: hostingView.fittingSize),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window?.title = "Matrix Mixer"
            window?.contentView = hostingView
            window?.isReleasedWhenClosed = false
            window?.delegate = self

            // Re-fit the window whenever the source-row count can change: the
            // input-channel signals fire on the main thread after the published
            // value updates, so `refitToContent` sees the new layout.
            let vm = AppState.shared.viewModel
            let triggers: [AnyPublisher<Void, Never>] = [
                vm.$activeInputChannels.map { _ in () }.eraseToAnyPublisher(),
                vm.$hostConfiguredInputChannels.map { _ in () }.eraseToAnyPublisher(),
                vm.$inputSource.map { _ in () }.eraseToAnyPublisher(),
                vm.$i2sInputChannels.map { _ in () }.eraseToAnyPublisher(),
            ]
            rowCountCancellable = Publishers.MergeMany(triggers)
                .receive(on: RunLoop.main)
                .sink { [weak self] in self?.refitToContent() }

            let onboarding = OnboardingCoordinator.shared
            tourCancellable = Publishers.Merge(
                onboarding.$basicsTourIndex.map { _ in () },
                onboarding.$basicsTourRunning.map { _ in () })
                .receive(on: RunLoop.main)
                .sink { [weak self] in self?.syncCoachMark() }
        }

        // Re-evaluate sizing/resizability each time: the 8-channel matrix (8×8)
        // can exceed the screen, so it is resizable and clamped to the visible
        // frame (the view scrolls); the stereo matrix stays fixed-size.  Doing
        // this on every show() keeps it correct across RP2040 ↔ RP2350 swaps.
        if let window = window, let hostingView = window.contentView {
            let eightCh = AppState.shared.viewModel.supports8chInput
            if eightCh {
                window.styleMask.insert(.resizable)
            } else {
                window.styleMask.remove(.resizable)
            }
            let fitting = hostingView.fittingSize
            window.setContentSize(eightCh ? Self.clampToScreen(fitting) : fitting)
        }

        window?.center()
        window?.makeKeyAndOrderFront(nil)
        isVisible = true
        syncCoachMark()
    }

    /// Shows or hides the tour's card beside this window, according to whether
    /// the step on screen is one of the ones taught in here.
    private func syncCoachMark() {
        guard isVisible, let window,
              OnboardingCoordinator.shared.basicsTourStep?.host == .matrixMixer else {
            CoachMarkPanelController.shared.hide()
            return
        }
        CoachMarkPanelController.shared.show(beside: window)
    }

    /// Resize the window to fit its current SwiftUI content.  Called when the
    /// matrix source-row count changes while the window is open so it never leaves
    /// dead space, nor clips into scrollbars, as rows appear/disappear.  Mirrors the sizing rule in `show()`: the
    /// 8-channel-capable window is clamped to the screen (and still scrolls when a
    /// genuine 8-row matrix is taller than the display); the stereo window fits
    /// exactly.
    private func refitToContent() {
        guard isVisible, let window = window, let hostingView = window.contentView else { return }
        // Let SwiftUI relayout the hosting view before measuring its fitting size.
        DispatchQueue.main.async {
            hostingView.layoutSubtreeIfNeeded()
            let fitting = hostingView.fittingSize
            guard fitting.width > 0, fitting.height > 0 else { return }
            let eightCh = AppState.shared.viewModel.supports8chInput
            let target = eightCh ? Self.clampToScreen(fitting) : fitting
            let current = window.contentRect(forFrameRect: window.frame).size
            guard abs(target.width - current.width) > 0.5 || abs(target.height - current.height) > 0.5 else { return }
            // Convert the target content size to a full frame and anchor the
            // window's top-left corner so only the bottom edge moves.
            var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: target))
            frame.origin.x = window.frame.origin.x
            frame.origin.y = window.frame.maxY - frame.height
            window.setFrame(frame, display: true, animate: true)
        }
    }

    /// Clamp a desired content size to ~90% of the active screen's visible frame
    /// so a tall 8-channel matrix never opens larger than the display.
    private static func clampToScreen(_ size: NSSize) -> NSSize {
        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1280, height: 800)
        return NSSize(width: min(size.width, screen.width * 0.95),
                      height: min(size.height, screen.height * 0.90))
    }

    func hide() {
        CoachMarkPanelController.shared.hide()
        window?.orderOut(nil)
        isVisible = false
    }

    /// Floats the window above the console for the duration of a coach mark.
    ///
    /// The tour dims the console and swallows clicks there, but a click on a
    /// dimmed window still raises it in AppKit, which would bury the very
    /// window the current step is pointing at.
    func setFloating(_ floating: Bool) {
        window?.level = floating ? .floating : .normal
    }
}

extension MatrixMixerWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        isVisible = false
        CoachMarkPanelController.shared.hide()

        // Closing this window while it hosts a coach mark would strand the
        // tour: the card beside it goes with it, and the dimmed console has no
        // Next button of its own.  Read as "enough of this", so the tour steps
        // past everything hosted here and carries on in the main window.
        let onboarding = OnboardingCoordinator.shared
        while onboarding.basicsTourStep?.host == .matrixMixer {
            onboarding.basicsTourNext()
        }
    }
}

// MARK: - Stats Window Controller
class StatsWindowController: NSObject, ObservableObject {
    private var window: NSWindow?
    private var statsVM: StatsViewModel?
    @Published var isVisible: Bool = false

    func toggle(transport: any DeviceTransport) {
        if isVisible {
            hide()
        } else {
            show(transport: transport)
        }
    }

    func show(transport: any DeviceTransport) {
        if window == nil {
            statsVM = StatsViewModel(transport: transport)
            let statsView = StatsView(vm: statsVM!)

            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 960, height: 660),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window?.title = "System Statistics"
            window?.contentView = NSHostingView(rootView: statsView.onboardingHint("stats"))
            window?.isReleasedWhenClosed = false
            window?.delegate = self
            window?.contentMinSize = NSSize(width: 900, height: 480)
        }

        window?.center()
        window?.makeKeyAndOrderFront(nil)
        isVisible = true
    }

    func hide() {
        window?.orderOut(nil)
        isVisible = false
    }
}

extension StatsWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        isVisible = false
    }
}

// MARK: - Graph Pop-Out Window Controller

class GraphWindowController: NSObject, ObservableObject {
    private var window: NSWindow?
    @Published var isVisible: Bool = false

    func show(vm: DSPViewModel) {
        if window == nil {
            let graphContent = GraphPopOutView(vm: vm)
                .environmentObject(self)

            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window?.title = "Filter Response"
            window?.contentView = NSHostingView(rootView: graphContent)
            window?.isReleasedWhenClosed = false
            window?.minSize = NSSize(width: 500, height: 250)
            window?.delegate = self
        }

        window?.center()
        window?.makeKeyAndOrderFront(nil)
        withAnimation(.easeInOut(duration: 0.25)) {
            isVisible = true
        }
    }

    func hide() {
        window?.orderOut(nil)
        withAnimation(.easeInOut(duration: 0.25)) {
            isVisible = false
        }
    }
}

extension GraphWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        withAnimation(.easeInOut(duration: 0.25)) {
            isVisible = false
        }
    }
}

struct GraphPopOutView: View {
    @ObservedObject var vm: DSPViewModel
    @ObservedObject private var settings = AppSettings.shared
    @State private var popoutVisibility: [Int: Bool] = [:]

    private func initVisibility() {
        guard popoutVisibility.isEmpty else { return }
        // Start with active inputs + enabled outputs visible
        var vis: [Int: Bool] = [:]
        for ch in 0..<vm.numMatrixInputs { vis[ch] = true }
        for i in 0..<vm.numOutputChannels {
            vis[vm.eqChannel(forOutput: i)] = vm.outputEnabled[i]
        }
        popoutVisibility = vis
    }

    var body: some View {
        VStack(spacing: 0) {
            if settings.popoutGraphFollowsSelection {
                BodePlotView(vm: vm, isPopOut: true)
                    .padding()
                GraphLegend(vm: vm)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            } else {
                BodePlotView(vm: vm, isPopOut: true, visibilityOverride: $popoutVisibility)
                    .padding()
                GraphLegend(vm: vm, visibilityOverride: $popoutVisibility)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear { initVisibility() }
    }
}

/// Sheet showing how far a configuration import has got.  Applying a document
/// is several hundred control transfers; without it the window sits looking
/// unresponsive while the device is half-configured.
///
/// Presented as a sheet rather than a modal alert so the apply's main-queue
/// steps keep running: a nested modal loop would stall them.
private final class ConfigurationProgressSheet {
    private let bar = NSProgressIndicator()
    private var sheet: NSWindow?
    private weak var host: NSWindow?

    func begin() {
        guard let host = NSApp.keyWindow ?? NSApp.mainWindow else { return }

        let label = NSTextField(labelWithString: "Writing settings to the device...")
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.doubleValue = 0
        bar.widthAnchor.constraint(equalToConstant: 280).isActive = true

        let stack = NSStackView(views: [label, bar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)

        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled],
                             backing: .buffered, defer: false)
        sheet.contentView = stack
        sheet.setContentSize(stack.fittingSize)

        self.host = host
        self.sheet = sheet
        host.beginSheet(sheet)
    }

    func update(_ fraction: Double) {
        bar.doubleValue = fraction
    }

    func end() {
        guard let sheet else { return }
        host?.endSheet(sheet)
        self.sheet = nil
    }
}

// MARK: - File Menu Actions
struct FileMenuActions {
    static func importFilters() {
        let panel = NSOpenPanel()
        panel.title = "Import Filters"
        panel.allowedContentTypes = [.plainText]
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let contents = try String(contentsOf: url, encoding: .utf8)

            if contents.hasPrefix("# DSPi Console") {
                // DSPi Console format - parse and show multi-channel picker
                if let parsed = parseDSPiFile(contents) {
                    showMultiChannelPicker(file: parsed)
                } else {
                    showError("Failed to parse DSPi Console filter file")
                }
            } else {
                // REW format - parse and show single-channel picker
                let parsed = parseREWFile(contents)
                if parsed.filters.isEmpty {
                    showError("No valid filters found in file")
                } else {
                    showSingleChannelPicker(parsed)
                }
            }
        } catch {
            showError("Failed to read file: \(error.localizedDescription)")
        }
    }

    static func exportFilters() {
        let panel = NSSavePanel()
        panel.title = "Export Filters"
        panel.nameFieldStringValue = "DSPi Filters.txt"
        panel.allowedContentTypes = [.plainText]

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let output = generateExportString()

        do {
            try output.write(to: url, atomically: true, encoding: .utf8)
            showSuccess("Filters exported successfully")
        } catch {
            showError("Failed to write file: \(error.localizedDescription)")
        }
    }

    // MARK: - Device Configuration Files

    /// Content types offered by the configuration panels.  The `.dspipreset`
    /// type is created from the extension rather than declared in the bundle:
    /// the app's Info.plist is generated, so there is nowhere to export a real
    /// UTI, and a dynamic type is enough for the panels to filter correctly.
    private static var configurationTypes: [UTType] {
        var types: [UTType] = []
        if let type = UTType(filenameExtension: PresetDocument.fileExtension) { types.append(type) }
        types.append(.json)
        return types
    }

    static func exportConfiguration() {
        let vm = AppState.shared.viewModel
        guard vm.isDeviceConnected else {
            showError("No device connected.")
            return
        }

        // The document's channel ids depend on the platform (id 4 is an output
        // on RP2040 and an input on RP2350), so a file written before the device has
        // identified itself could land on the wrong channels elsewhere.
        guard !vm.platformName.isEmpty else {
            showError("Still identifying the device. Try again in a moment.")
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export Device Configuration"
        panel.nameFieldStringValue = "DSPi Configuration.\(PresetDocument.fileExtension)"
        panel.allowedContentTypes = configurationTypes

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let doc = PresetDocument.capture(from: vm,
                                         name: url.deletingPathExtension().lastPathComponent)
        do {
            try PresetDocumentFile.encode(doc).write(to: url, options: .atomic)
        } catch {
            showError("Failed to write file: \(error.localizedDescription)")
            return
        }

        // Count the bands that actually do something, not the empty slots that
        // pad every bank out to its full width.
        let bands = doc.channels.reduce(0) { $0 + $1.eq.filter { $0.type != 0 }.count }
        let xover = doc.channels.reduce(0) { $0 + $1.crossover.filter { $0.type != 0 }.count }
        showSuccess("""
            Configuration exported.

            \(doc.channels.count) channels, \(bands) active EQ bands, \
            \(xover) crossover bands, \(doc.matrix.count) crosspoints.
            """)
    }

    static func importConfiguration() {
        let vm = AppState.shared.viewModel
        guard vm.isDeviceConnected else {
            showError("No device connected.")
            return
        }

        let panel = NSOpenPanel()
        panel.title = "Import Device Configuration"
        panel.allowedContentTypes = configurationTypes
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let doc: PresetDocument
        do {
            doc = try PresetDocumentFile.decode(try Data(contentsOf: url))
        } catch {
            showError(error.localizedDescription)
            return
        }

        guard let options = askImportOptions(doc, vm: vm) else { return }

        let progress = ConfigurationProgressSheet()
        progress.begin()
        PresetDocumentApply.apply(doc, to: vm, options: options,
                                  progress: { progress.update($0) }) { report in
            progress.end()
            if report.lockedOut {
                showError("The configuration was not applied: \(DeviceLock.refusalMessage).")
            } else {
                showImportResult(report)
            }
        }
    }

    /// Ask what to bring in.  Audio processing is the point of the file so it is
    /// fixed on; volume and physical wiring are opt-in, since neither
    /// necessarily belongs to the machine the file is being applied to.
    /// Returns nil when the user cancels.
    private static func askImportOptions(_ doc: PresetDocument, vm: DSPViewModel) -> PresetApplyOptions? {
        let alert = NSAlert()
        alert.messageText = "Import Device Configuration"
        alert.alertStyle = .informational

        var provenance: [String] = []
        if let platform = doc.meta.platform, !platform.isEmpty { provenance.append(platform) }
        if let firmware = doc.meta.firmwareVersion, !firmware.isEmpty {
            provenance.append("firmware \(firmware)")
        }
        if !doc.meta.savedUtc.isEmpty, let saved = ISO8601DateFormatter().date(from: doc.meta.savedUtc) {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            provenance.append(formatter.string(from: saved))
        }

        var informative = provenance.isEmpty
            ? "Applies the settings in this file to the connected device."
            : "Saved from \(provenance.joined(separator: ", "))."

        // A file from a device with a different channel count still applies; say
        // so up front rather than leaving it to be discovered in the report.
        if let source = doc.meta.platform, !source.isEmpty, !vm.platformName.isEmpty,
           source.caseInsensitiveCompare(vm.platformName) != .orderedSame {
            informative += "\n\nThis file came from a \(source) device and you are connected to "
                         + "\(vm.platformName). Anything the connected device doesn't have will be skipped."
        }
        informative += "\n\nEQ, crossover, delays, gains, routing and the DSP features are always applied."
        alert.informativeText = informative

        let volumeCheck = NSButton(checkboxWithTitle: "Volume levels (master and listening volume)",
                                   target: nil, action: nil)
        let ioCheck = NSButton(checkboxWithTitle: "Hardware I/O (GPIO pins, clocks, ADAT, inputs, output limiters, AC-3/DTS decoding)",
                               target: nil, action: nil)

        let accessory = NSStackView(views: [volumeCheck, ioCheck])
        accessory.orientation = .vertical
        accessory.alignment = .leading
        accessory.spacing = 6
        accessory.setFrameSize(NSSize(width: 340, height: 48))
        alert.accessoryView = accessory

        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }

        return PresetApplyOptions(audioProcessing: true,
                                  volumeLevels: volumeCheck.state == .on,
                                  hardwareIO: ioCheck.state == .on)
    }

    private static func showImportResult(_ report: PresetApplyReport) {
        var lines = ["""
            Applied \(report.channelsApplied) channels, \(report.bandsApplied) EQ bands, \
            \(report.crossoverBandsApplied) crossover bands, \(report.crosspointsApplied) crosspoints.
            """]

        if !report.missingChannels.isEmpty {
            lines.append("Not present on this device: \(report.missingChannels.joined(separator: ", "))")
        }
        for skipped in report.skipped {
            lines.append("Skipped: \(skipped)")
        }

        // Everything landed in RAM.  Saying so avoids the trap of power-cycling
        // and losing the whole import.  "Preset slot" rather than "preset", to
        // keep it distinct from the file that was just imported.
        lines.append("These changes are live but not yet stored on the device. "
                   + "Save them to a preset slot to keep them.")

        let text = lines.joined(separator: "\n\n")
        // Anything the device refused or couldn't do isn't a success, so don't
        // put a "Success" heading over it.
        if report.isClean {
            showSuccess(text)
        } else {
            let alert = NSAlert()
            alert.messageText = "Import Device Configuration"
            alert.informativeText = text
            alert.alertStyle = .informational
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    /// Persist the device's current live master volume to its independent
    /// (mode 0) storage, so the value survives a reboot. Action runs on a
    /// background queue because the underlying USB control transfer is
    /// synchronous and we don't want to stall the menu / main thread.
    static func saveMasterVolume() {
        let vm = AppState.shared.viewModel
        guard vm.isDeviceConnected else {
            showError("No device connected.")
            return
        }
        let savedDB = vm.masterVolumeDB
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = vm.saveMasterVolume()
            DispatchQueue.main.async {
                if ok {
                    let display = savedDB <= -128 ? "−∞ dB (mute)" : String(format: "%.1f dB", savedDB)
                    showSuccess("Master volume saved (\(display)). It will be applied on next boot.")
                } else {
                    showError("Failed to save master volume — the device did not acknowledge the request.")
                }
            }
        }
    }

    /// Persist the device's current live output configuration (output pins,
    /// output types, I2S clocks, S/PDIF RX pin, output limiters) to its
    /// independent (directory) storage so it survives a reboot. Relevant in
    /// INDEPENDENT mode, where per-field edits apply live but only persist
    /// after an explicit save. Runs on a background queue because the underlying USB control transfer
    /// is synchronous.
    static func saveOutputConfig() {
        let vm = AppState.shared.viewModel
        guard vm.isDeviceConnected else {
            showError("No device connected.")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = vm.saveOutputConfigResult()
            DispatchQueue.main.async {
                switch result {
                case .success:
                    showSuccess("Output configuration saved. It will be applied on next boot.")
                case .failure(.locked):
                    showError("Failed to save output configuration: \(DeviceLock.refusalMessage).")
                case .failure:
                    showError("Failed to save output configuration. The device did not acknowledge the request.")
                }
            }
        }
    }

    // MARK: - Parsing

    struct ParsedREWFile {
        var filters: [FilterParams] = []
        /// REW and AutoEQ lead their exports with the preamp cut that keeps the
        /// filter set from clipping; nil when the file carries none.
        var preamp: Float? = nil
    }

    private static func parseREWFile(_ contents: String) -> ParsedREWFile {
        var parsed = ParsedREWFile()

        for line in contents.components(separatedBy: .newlines) {
            if let preamp = FilterFile.parsePreamp(line: line) {
                parsed.preamp = preamp
                continue
            }
            guard let band = FilterFile.parse(line: line) else { continue }
            // Disabled entries are dropped rather than kept as flat placeholders:
            // a REW file numbers its own slots, so packing the enabled ones is
            // what the user expects when importing into our band layout.
            guard band.enabled else { continue }
            parsed.filters.append(band.params)
        }

        return parsed
    }

    struct ParsedChannelData {
        var filters: [FilterParams]
        var enableState: Bool? // nil = no state info (input, or legacy format)
        // nil (not merely empty) means the file carried no such section, so the
        // import must leave the device's current values alone rather than
        // clearing them - older files have neither.
        var xover: [FilterParams]? = nil
        var preamp: Float? = nil
    }

    struct ParsedDSPiFile {
        var channels: [Int: ParsedChannelData]
        /// Version stamp from the file, or 1 when it predates the stamp.
        var formatVersion: Int
    }

    static func parseDSPiFile(_ contents: String) -> ParsedDSPiFile? {
        let vm = AppState.shared.viewModel
        var result: [Int: ParsedChannelData] = [:]
        var formatVersion = 1
        var currentChannel: Int? = nil

        // Header content is keyed by channel index, never by name, so a renamed
        // channel still round-trips.  The output state suffix is optional so a
        // hand-edited file still loads (the enable state is then left alone).
        let inputPattern = try? NSRegularExpression(pattern: "^Input\\s+(\\d+):")
        let outputPattern = try? NSRegularExpression(pattern: "^Output\\s+(\\d+):.*?(?:\\s*\\((Enabled|Disabled)\\))?\\s*$")

        for line in contents.components(separatedBy: .newlines) {
            if let version = FilterFile.parseFormatVersion(line: line) {
                formatVersion = version
                continue
            }

            // Check for channel header [...]
            if line.hasPrefix("[") && line.hasSuffix("]") {
                let headerContent = String(line.dropFirst().dropLast())
                // A header we don't recognise ends the previous section rather
                // than leaving it open, or its bands would land on the wrong
                // channel.
                currentChannel = nil

                // [Input N: Name]
                if let match = inputPattern?.firstMatch(in: headerContent, options: [], range: NSRange(headerContent.startIndex..., in: headerContent)),
                   let idxRange = Range(match.range(at: 1), in: headerContent),
                   let inputIdx = Int(headerContent[idxRange]),
                   inputIdx >= 0 && inputIdx < vm.chOut1 {
                    currentChannel = inputIdx
                    result[inputIdx] = ParsedChannelData(filters: [], enableState: nil)
                }
                // Legacy input headers (pre-index format): [USB L] / [USB R]
                else if headerContent == "USB L" {
                    currentChannel = 0
                    result[0] = ParsedChannelData(filters: [], enableState: nil)
                } else if headerContent == "USB R" {
                    currentChannel = 1
                    result[1] = ParsedChannelData(filters: [], enableState: nil)
                }
                // [Output N: Name (Enabled/Disabled)]
                else if let match = outputPattern?.firstMatch(in: headerContent, options: [], range: NSRange(headerContent.startIndex..., in: headerContent)),
                        let idxRange = Range(match.range(at: 1), in: headerContent),
                        let outputIdx = Int(headerContent[idxRange]),
                        outputIdx >= 0 && outputIdx < vm.numOutputChannels {
                    let eqCh = vm.eqChannel(forOutput: outputIdx)
                    let enabled = Range(match.range(at: 2), in: headerContent)
                        .map { headerContent[$0] == "Enabled" }
                    currentChannel = eqCh
                    result[eqCh] = ParsedChannelData(filters: [], enableState: enabled)
                }
                // A file from DSPi Console for Windows, whose sections are keyed
                // by the built-in channel name rather than by index.
                else if let ref = FilterFile.windowsChannel(header: headerContent) {
                    switch ref {
                    case .input(let input) where input < vm.chOut1:
                        currentChannel = input
                        result[input] = ParsedChannelData(filters: [], enableState: nil)
                    case .output(let output) where output < vm.numOutputChannels:
                        let eqCh = vm.eqChannel(forOutput: output)
                        currentChannel = eqCh
                        result[eqCh] = ParsedChannelData(filters: [], enableState: nil)
                    default:
                        break   // a channel this platform doesn't have
                    }
                }
                // Backward compat: old channel names (map to V16 output channels)
                else if headerContent == "Out L" {
                    currentChannel = vm.eqChannel(forOutput: 0)
                    result[vm.eqChannel(forOutput: 0)] = ParsedChannelData(filters: [], enableState: nil)
                } else if headerContent == "Out R" {
                    currentChannel = vm.eqChannel(forOutput: 1)
                    result[vm.eqChannel(forOutput: 1)] = ParsedChannelData(filters: [], enableState: nil)
                }
                continue
            }

            guard let channel = currentChannel else { continue }

            if let preamp = FilterFile.parsePreamp(line: line) {
                result[channel]?.preamp = preamp
                continue
            }

            // Parse band line.  Unlike the REW path, an OFF/unknown entry keeps
            // its slot as a flat placeholder so band indices stay aligned with
            // the file.
            guard let band = FilterFile.parse(line: line) else { continue }
            let params = band.enabled ? band.params : FilterParams(type: .flat)

            switch band.bank {
            case .peq:
                result[channel]?.filters.append(params)
            case .crossover:
                var xover = result[channel]?.xover ?? []
                xover.append(params)
                result[channel]?.xover = xover
            }
        }

        return result.isEmpty ? nil : ParsedDSPiFile(channels: result, formatVersion: formatVersion)
    }

    // MARK: - Export

    static func generateExportString() -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var output = "# DSPi Console Filter Settings\n"
        output += "# Exported: \(dateFormatter.string(from: Date()))\n"
        output += "# Format: \(FilterFile.formatVersion)\n\n"

        let vm = AppState.shared.viewModel

        // Input channels.  Headers are keyed by index, with the (renameable)
        // channel name carried alongside for readability only.  Only the
        // currently active inputs are written - the inactive ones aren't
        // editable in the UI, so exporting their banks would be noise.
        for eqCh in 0..<vm.numMatrixInputs {
            output += "[Input \(eqCh): \(vm.channelNames[eqCh])]\n"
            output += FilterFile.formatPreamp(vm.preampDB[eqCh])
            for (i, filter) in (vm.channelData[eqCh] ?? []).enumerated() {
                output += FilterFile.format(index: i + 1, band: filter)
            }
            output += "\n"
        }

        // Output channels (platform-aware).  Each carries its PEQ bank and, on
        // crossover-capable firmware, its four crossover bands.
        for outputIdx in 0..<vm.numOutputChannels {
            let eqCh = vm.eqChannel(forOutput: outputIdx)
            let name = vm.channelNames[eqCh]
            let state = vm.outputEnabled[outputIdx] ? "Enabled" : "Disabled"
            output += "[Output \(outputIdx): \(name) (\(state))]\n"
            for (i, filter) in (vm.channelData[eqCh] ?? []).enumerated() {
                output += FilterFile.format(index: i + 1, band: filter)
            }
            if vm.firmwareSupportsCrossover {
                for (i, band) in (vm.xoverData[eqCh] ?? []).enumerated() {
                    output += FilterFile.format(bank: .crossover, index: i + 1, band: band)
                }
            }
            output += "\n"
        }

        return output
    }

    // MARK: - Dialogs

    private static func showSingleChannelPicker(_ file: ParsedREWFile) {
        let alert = NSAlert()
        alert.messageText = "Import Filters"
        var prompt = "Found \(file.filters.count) filter(s)"
        if let preamp = file.preamp {
            prompt += String(format: " and a %+.1f dB preamp", preamp)
        }
        alert.informativeText = prompt + ". Select which channel(s) to apply them to:"
        alert.alertStyle = .informational

        let accessory = NSStackView()
        accessory.orientation = .vertical
        accessory.alignment = .leading
        accessory.spacing = 8

        let vm = AppState.shared.viewModel
        var checkboxes: [NSButton] = []

        // Active input channels (checked by default)
        for eqCh in 0..<vm.numMatrixInputs {
            let checkbox = NSButton(checkboxWithTitle: vm.channelNames[eqCh], target: nil, action: nil)
            checkbox.tag = eqCh
            checkbox.state = .on
            checkboxes.append(checkbox)
            accessory.addArrangedSubview(checkbox)
        }

        // Enabled output channels (unchecked by default)
        for outputIdx in 0..<vm.numOutputChannels where vm.outputEnabled[outputIdx] {
            let eqCh = vm.eqChannel(forOutput: outputIdx)
            let checkbox = NSButton(checkboxWithTitle: vm.channelNames[eqCh], target: nil, action: nil)
            checkbox.tag = eqCh
            checkbox.state = .off
            checkboxes.append(checkbox)
            accessory.addArrangedSubview(checkbox)
        }

        accessory.setFrameSize(NSSize(width: 200, height: CGFloat(checkboxes.count * 24)))
        alert.accessoryView = accessory

        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var report = ImportReport()
        var importedCount = 0
        for checkbox in checkboxes where checkbox.state == .on {
            let eqCh = checkbox.tag
            report.merge(applyFilters(file.filters, to: eqCh))
            // Preamp is an input-only trim; outputs have no equivalent, so a
            // REW file's preamp is dropped when targeting one.
            if let preamp = file.preamp {
                if eqCh < vm.chOut1 {
                    vm.setPreampChannel(channel: eqCh, db: preamp)
                } else {
                    report.preampDropped = true
                }
            }
            importedCount += 1
        }
        if importedCount > 0 {
            showSuccess("Filters imported to \(importedCount) channel(s)" + report.notes)
        }
    }

    private static func showMultiChannelPicker(file: ParsedDSPiFile) {
        let channelFilters = file.channels

        let alert = NSAlert()
        alert.messageText = "Import Filters"
        alert.informativeText = "This file contains filter settings for multiple channels. Select which channels to import:"
        alert.alertStyle = .informational

        let accessory = NSStackView()
        accessory.orientation = .vertical
        accessory.alignment = .leading
        accessory.spacing = 8

        let vm = AppState.shared.viewModel
        var checkboxes: [NSButton] = []

        // Show channels in order: inputs then outputs (full unified range).
        for eqCh in 0..<vm.numChannels {
            guard channelFilters[eqCh] != nil else { continue }
            let name = eqCh < vm.channelNames.count ? vm.channelNames[eqCh] : "Ch \(eqCh)"

            let checkbox = NSButton(checkboxWithTitle: name, target: nil, action: nil)
            checkbox.tag = eqCh
            checkbox.state = .on
            checkboxes.append(checkbox)
            accessory.addArrangedSubview(checkbox)
        }

        accessory.setFrameSize(NSSize(width: 200, height: CGFloat(checkboxes.count * 24)))
        alert.accessoryView = accessory

        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var report = ImportReport()
        // A file from a newer build may carry sections this one doesn't know
        // about, and they'd be dropped silently otherwise.
        report.newerFormat = file.formatVersion > FilterFile.formatVersion

        for checkbox in checkboxes where checkbox.state == .on {
            let eqCh = checkbox.tag
            guard let data = channelFilters[eqCh] else { continue }

            report.merge(applyFilters(data.filters, to: eqCh))
            if let preamp = data.preamp, eqCh < vm.chOut1 {
                vm.setPreampChannel(channel: eqCh, db: preamp)
            }
            if let xover = data.xover {
                applyCrossover(xover, to: eqCh, report: &report)
            }
            // Restore enable/disable state for output channels
            if eqCh >= vm.chOut1, let enabled = data.enableState {
                vm.setOutputEnable(output: eqCh - vm.chOut1, enabled: enabled)
            }
        }
        showSuccess("Filters imported successfully" + report.notes)
    }

    // MARK: - Applying

    /// What an import couldn't carry across, so the confirmation can say so
    /// instead of leaving the user to spot it.
    private struct ImportReport {
        var truncated = 0                     // filters past the channel's band count
        var unsupported: Set<FilterType> = [] // types this firmware would reject
        var crossoverSkipped = false
        var preampDropped = false
        var newerFormat = false

        mutating func merge(_ other: ImportReport) {
            truncated = max(truncated, other.truncated)
            unsupported.formUnion(other.unsupported)
            crossoverSkipped = crossoverSkipped || other.crossoverSkipped
            preampDropped = preampDropped || other.preampDropped
            newerFormat = newerFormat || other.newerFormat
        }

        var notes: String {
            var lines: [String] = []
            if truncated > 0 {
                lines.append("\(truncated) filter(s) past the end of each channel's band bank were not applied.")
            }
            if !unsupported.isEmpty {
                let names = unsupported.map(\.name).sorted().joined(separator: ", ")
                lines.append("Skipped filter types the connected firmware doesn't support: \(names).")
            }
            if crossoverSkipped {
                lines.append("Crossover settings were skipped - the connected firmware doesn't support crossovers.")
            }
            if preampDropped {
                lines.append("The file's preamp was not applied to output channels, which have no input trim.")
            }
            if newerFormat {
                lines.append("This file was written by a newer version of DSPi Console; some settings may have been ignored.")
            }
            return lines.isEmpty ? "" : "\n\n" + lines.joined(separator: "\n")
        }
    }

    @discardableResult
    private static func applyFilters(_ filters: [FilterParams], to channelIndex: Int) -> ImportReport {
        let vm = AppState.shared.viewModel
        var report = ImportReport()
        let bandCount = vm.channelData[channelIndex]?.count ?? 10
        report.truncated = max(0, filters.count - bandCount)

        for band in 0..<bandCount {
            // Bands past the end of the file are cleared, so an import fully
            // replaces the bank rather than leaving stale filters behind.
            var p = band < filters.count ? filters[band] : FilterParams(type: .flat)
            if isUnsupported(p.type, vm: vm) {
                report.unsupported.insert(p.type)
                p = FilterParams(type: .flat)
            }
            vm.setFilter(ch: channelIndex, band: band, p: p)
        }

        return report
    }

    private static func applyCrossover(_ bands: [FilterParams], to channelIndex: Int, report: inout ImportReport) {
        let vm = AppState.shared.viewModel
        guard channelIndex >= vm.chOut1 else { return }
        if vm.isDeviceConnected && !vm.firmwareSupportsCrossover {
            report.crossoverSkipped = true
            return
        }

        for band in 0..<DSPViewModel.crossoverBandsPerChannel {
            let p = band < bands.count ? bands[band] : FilterParams(type: .flat)
            vm.setCrossoverBand(ch: channelIndex, localBand: band, p: p)
        }
    }

    /// True when the connected firmware would reject this filter type.
    private static func isUnsupported(_ type: FilterType, vm: DSPViewModel) -> Bool {
        !vm.firmwareSupports(filterType: type)
    }

    // MARK: - Alerts

    private static func showSuccess(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Success"
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Error"
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

// MARK: - Tools Menu Actions
struct ToolsMenuActions {
    static func commitParameters() {
        let vm = AppState.shared.viewModel
        guard vm.isDeviceConnected else {
            showError("Not connected to device")
            return
        }

        let slot = vm.activePresetSlot
        let alert = NSAlert()
        alert.messageText = "Save Preset"
        alert.informativeText = "Save current parameters to preset slot \(slot + 1)?"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            let result = vm.savePreset(slot: slot, activeSlot: slot)
            switch result {
            case PRESET_OK:
                showSuccess("Preset saved successfully")
            default:
                showError("Failed to save preset (\(presetFailureText(result)))")
            }
        }
    }

    static func revertToSaved() {
        let alert = NSAlert()
        alert.messageText = "Revert to Saved"
        alert.informativeText = "Revert to last saved parameters?\n\nCurrent unsaved changes will be lost."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Revert")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            let vm = AppState.shared.viewModel
            guard vm.isDeviceConnected else {
                showError("Not connected to device")
                return
            }
            let result = vm.loadParams()
            switch result {
            case FLASH_OK:
                showSuccess("Parameters reverted successfully")
            case FLASH_ERR_NO_DATA:
                showInfo("No saved parameters found.\n\nThe device is using factory defaults.")
            case FLASH_ERR_CRC:
                showError("Saved data is corrupted")
            default:
                showError("Failed to load parameters")
            }
        }
    }

    static func factoryReset() {
        let alert = NSAlert()
        alert.messageText = "Factory Reset"
        alert.informativeText = "Do you wish to clear all active parameters?\n\nThis will not overwrite your saved parameters unless you run 'Commit Parameters'."
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            let vm = AppState.shared.viewModel
            guard vm.isDeviceConnected else {
                showError("Not connected to device")
                return
            }
            let result = vm.factoryReset()
            switch result {
            case FLASH_OK:
                showSuccess("Factory reset complete")
            default:
                showError("Failed to reset parameters")
            }
        }
    }

    private static func showSuccess(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Success"
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Error"
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func showInfo(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Information"
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

// MARK: - AutoEQ Menu Actions
struct AutoEQMenuActions {
    static var rebuildWindowController: AutoEQRebuildWindowController?

    static func updateDatabase() {
        let manager = AutoEQManager.shared

        let alert = NSAlert()
        alert.messageText = "Update AutoEQ Database"
        alert.informativeText = "Current database: \(manager.databaseDate ?? "Unknown")\nEntries: \(manager.entries.count)\n\nChoose an update method:"
        alert.alertStyle = .informational

        alert.addButton(withTitle: "Rebuild from GitHub")
        alert.addButton(withTitle: "Import File...")
        if manager.hasUserDatabase {
            alert.addButton(withTitle: "Reset to Built-in")
        }
        alert.addButton(withTitle: "Cancel")

        let response = alert.runModal()

        switch response {
        case .alertFirstButtonReturn:
            // Rebuild from GitHub
            showRebuildConfirmation()
        case .alertSecondButtonReturn:
            // Import File
            importDatabase()
        case .alertThirdButtonReturn where manager.hasUserDatabase:
            // Reset to Built-in
            do {
                try manager.resetToBuiltInDatabase()
                showSuccess("Reset to built-in database.\nEntries: \(manager.entries.count)")
            } catch {
                showError("Failed to reset: \(error.localizedDescription)")
            }
        default:
            break
        }
    }

    private static func showRebuildConfirmation() {
        let alert = NSAlert()
        alert.messageText = "Rebuild AutoEQ Database"
        alert.informativeText = "You are about to rebuild the AutoEQ database by downloading all profiles from GitHub.\n\nThis requires an internet connection and may take several minutes.\n\nDo you wish to proceed?"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Rebuild")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            startRebuild()
        }
    }

    private static func startRebuild() {
        rebuildWindowController = AutoEQRebuildWindowController()
        rebuildWindowController?.show()

        Task {
            do {
                try await AutoEQManager.shared.rebuildDatabase()
                await MainActor.run {
                    // Keep window open briefly to show completion
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        rebuildWindowController?.close()
                        rebuildWindowController = nil
                        showSuccess("Database rebuilt successfully!\nEntries: \(AutoEQManager.shared.entries.count)")
                    }
                }
            } catch {
                await MainActor.run {
                    rebuildWindowController?.close()
                    rebuildWindowController = nil
                    showError("Rebuild failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private static func importDatabase() {
        let panel = NSOpenPanel()
        panel.title = "Import AutoEQ Database"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "Select an autoeq_database.json file."

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try AutoEQManager.shared.updateDatabaseFromFile(url)
            showSuccess("Database updated successfully.\nEntries: \(AutoEQManager.shared.entries.count)")
        } catch {
            showError("Failed to import database: \(error.localizedDescription)")
        }
    }

    private static func showSuccess(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Success"
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Error"
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

// MARK: - AutoEQ Rebuild Progress Window

struct AutoEQRebuildProgressView: View {
    @ObservedObject var manager = AutoEQManager.shared

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 40))
                .foregroundColor(.accentColor)

            Text("Rebuilding AutoEQ Database")
                .font(.headline)

            ProgressView(value: manager.rebuildProgress)
                .progressViewStyle(.linear)
                .frame(width: 280)

            Text(manager.rebuildStatus)
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(height: 20)

            if manager.rebuildProgress >= 1.0 {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title)
                    .foregroundColor(.green)
            }
        }
        .padding(30)
        .frame(width: 340)
    }
}

class AutoEQRebuildWindowController: NSObject {
    private var window: NSWindow?

    func show() {
        let progressView = AutoEQRebuildProgressView()

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window?.title = "Updating Database"
        window?.contentView = NSHostingView(rootView: progressView)
        window?.isReleasedWhenClosed = false
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
        window = nil
    }
}

// MARK: - Quit Interception

class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindowObserver: Any?
    private weak var originalWindowDelegate: NSWindowDelegate?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Network sharing is a persisted choice; bring the gateway up at launch
        // if it was on, rather than only when the Networking page is opened.
        let resumeSharing = UserDefaults.standard.bool(forKey: "LinkSharingEnabled")
        Logger(subsystem: "WeebLabs.DSPi-Console", category: "link")
            .notice("Launch: sharing preference is \(resumeSharing, privacy: .public)")
        if resumeSharing && !USBDevice.hardwareDisabled {
            _ = AppState.shared.linkService
        }
        // Likewise the hub browser: shared devices from other hubs reach the
        // picker only once the coordinator exists, so build it now if it has
        // anything to look for.
        let defaults = UserDefaults.standard
        if !USBDevice.hardwareDisabled, defaults.bool(forKey: "LinkLookForHubs")
            || !(defaults.stringArray(forKey: "LinkManualHubs") ?? []).isEmpty {
            _ = AppState.shared.linkClientCoordinator
        }

        // Find the main window once it appears and set ourselves as its delegate
        // so we can intercept the close button with windowShouldClose.
        mainWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let window = note.object as? NSWindow,
                  window.title == "DSPi Console" else { return }
            self.originalWindowDelegate = window.delegate
            window.delegate = self
            if let obs = self.mainWindowObserver {
                NotificationCenter.default.removeObserver(obs)
                self.mainWindowObserver = nil
            }
            // A gateway that starts at login goes straight to the menu bar.
            let menuBar = MenuBarController.shared
            if menuBar.showInMenuBar && menuBar.startMinimised {
                DispatchQueue.main.async { menuBar.minimise() }
            }
        }

        // Wi-Fi device links run once a device is adopted here or hubs are looked for.
        MainActor.assumeIsolated {
            _ = AppState.shared.linkStatusFeeder
            AppState.shared.followWiFiDiscoveryRule()
        }

        // Not under XCTest: the test bundle runs inside the app, and an update
        // alert there would sit modal and stall the run.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            AppUpdateChecker.shared.startAutomaticChecks()
        }
    }

    /// BYE to a device held over Wi-Fi, so the next Console connects with no prompt.
    func applicationWillTerminate(_ notification: Notification) {
        AppState.shared.linkHub.releaseWiFiForQuit()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let vm = AppState.shared.viewModel
        guard vm.isDeviceConnected, vm.hasUnsavedChanges else { return .terminateNow }

        let diff = vm.computeDiff()
        let action = PresetAlerts.showUnsavedChangesAlert(diff: diff)
        switch action {
        case .save:
            // Read on the main thread, before the save moves off it.
            let slot = vm.activePresetSlot
            DispatchQueue.global(qos: .userInitiated).async {
                if vm.presetNames[slot].isEmpty {
                    vm.setPresetName(slot: slot, name: "Preset \(slot + 1)")
                }
                let status = vm.savePreset(slot: slot, activeSlot: slot)
                DispatchQueue.main.async {
                    if status == PRESET_OK {
                        NSApp.reply(toApplicationShouldTerminate: true)
                    } else {
                        let alert = NSAlert()
                        alert.messageText = "Save Failed"
                        alert.informativeText = "Failed to save preset (\(presetFailureText(status))). Quit anyway?"
                        alert.alertStyle = .warning
                        alert.addButton(withTitle: "Quit")
                        alert.addButton(withTitle: "Cancel")
                        let quit = alert.runModal() == .alertFirstButtonReturn
                        if !quit { AppUpdateChecker.shared.quitCancelled() }
                        NSApp.reply(toApplicationShouldTerminate: quit)
                    }
                }
            }
            return .terminateLater
        case .discard:
            return .terminateNow
        case .cancel:
            AppUpdateChecker.shared.quitCancelled()
            return .terminateCancel
        }
    }
}

extension AppDelegate: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // With the menu bar item on, closing the window hides to the menu bar
        // and the gateway keeps serving; nothing is lost, so no prompt.
        if MenuBarController.shared.showInMenuBar {
            MenuBarController.shared.minimise()
            return false
        }
        // Otherwise route window close through app termination so the unsaved
        // changes prompt can prevent the close. NSApp.terminate triggers
        // applicationShouldTerminate, which handles Save/Discard/Cancel.
        // If the user cancels, terminateCancel keeps the window open.
        NSApp.terminate(nil)
        return false
    }

    // Forward all other delegate methods to SwiftUI's original window delegate
    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return originalWindowDelegate?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let delegate = originalWindowDelegate, delegate.responds(to: aSelector) {
            return delegate
        }
        return super.forwardingTarget(for: aSelector)
    }
}

/// Restores the standard "Settings..." menu item (Cmd+,) in the app menu. A
/// `Settings` scene provides this automatically; since Settings is now a plain
/// `Window` scene, we supply the item ourselves and open the window by id.
private struct SettingsCommand: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings...") {
                openWindow(id: "settings")
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}

/// Cmd+C / Cmd+V on the channel selected in the sidebar - the keyboard route to
/// the rows' existing "Copy/Paste Parameters" context-menu items, calling the
/// same view-model methods on `activeEqChannel`.
///
/// SwiftUI cannot add a key equivalent that competes with a system menu item:
/// commands added `after: .pasteboard` get their menu entry, but the system
/// Copy/Paste keep Cmd+C/Cmd+V and the custom items never fire. There is also
/// no way to inject into a system group, so the whole `.pasteboard` group is
/// replaced and its items re-supplied here.
///
/// Each item first offers the keystroke to the responder chain, so a focused
/// text field (channel rename, gain/delay fields) cuts, copies and pastes text
/// exactly as before; the channel clipboard only takes over when no responder
/// handles it. `Delete` deliberately carries no key equivalent, matching the
/// standard item - binding it to Backspace would route ordinary typing in text
/// fields through `delete:`, which erases the selection rather than the
/// preceding character.
private struct ChannelClipboardCommands: Commands {
    /// Returns true when a responder (a focused field editor) handled it.
    private func forwardToResponder(_ selector: Selector) -> Bool {
        NSApp.sendAction(selector, to: nil, from: nil)
    }

    var body: some Commands {
        CommandGroup(replacing: .pasteboard) {
            Button("Cut") { _ = forwardToResponder(#selector(NSText.cut(_:))) }
                .keyboardShortcut("x", modifiers: .command)

            Button("Copy") {
                if forwardToResponder(#selector(NSText.copy(_:))) { return }
                let vm = AppState.shared.viewModel
                guard let ch = vm.activeEqChannel, ch < vm.channelNames.count else { return }
                vm.copyChannelParams(eqChannel: ch, name: vm.channelNames[ch])
            }
            .keyboardShortcut("c", modifiers: .command)

            Button("Paste") {
                if forwardToResponder(#selector(NSText.paste(_:))) { return }
                let vm = AppState.shared.viewModel
                guard let ch = vm.activeEqChannel else { return }
                vm.pasteChannelParams(eqChannel: ch)
            }
            .keyboardShortcut("v", modifiers: .command)

            Button("Delete") { _ = forwardToResponder(#selector(NSText.delete(_:))) }

            Button("Select All") { _ = forwardToResponder(#selector(NSText.selectAll(_:))) }
                .keyboardShortcut("a", modifiers: .command)
        }
    }
}

// MARK: - App
@main
struct DSPi_ConsoleApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var statsWindowController = StatsWindowController()
    @StateObject private var loudnessWindowController = LoudnessWindowController()
    @StateObject private var crossfeedWindowController = CrossfeedWindowController()
    @StateObject private var psybassWindowController = PsychoacousticBassWindowController()
    @StateObject private var subharmWindowController = SubharmonicSynthWindowController()
    @StateObject private var tubeWindowController = TubeModellerWindowController()
    @StateObject private var upmixerWindowController = UpmixerWindowController()
    @StateObject private var spatializerWindowController = SpatializerWindowController()
    @StateObject private var levellerWindowController = VolumeLevellerWindowController()
    @StateObject private var autoEQBrowserController = AutoEQBrowserController()
    @StateObject private var matrixMixerWindowController = MatrixMixerWindowController()
    @StateObject private var graphWindowController = GraphWindowController()
    @StateObject private var interruptMonitorWindowController = InterruptMonitorWindowController()
    @StateObject private var testSignalsWindowController = TestSignalsWindowController()
    @StateObject private var spectrumWindowController = SpectrumAnalyserWindowController()
    @StateObject private var firmwareUpdateWindowController = FirmwareUpdateWindowController()
    @StateObject private var whatsNewWindowController = WhatsNewWindowController()
    // The shared instance, not a fresh one: AppKit-hosted tool windows read
    // the same coordinator for their first-open hints.
    @StateObject private var onboarding = OnboardingCoordinator.shared

    /// Release notes are not onboarding: they are shown after an update, never
    /// on a first run.  Someone seeing the app for the first time has nothing
    /// to catch up on, so a new install is simply marked as read.
    private func showReleaseNotesIfUnread() {
        if UserDefaults.standard.string(forKey: WhatsNew.lastShownKey) == nil {
            WhatsNew.markCurrentAsRead()
        } else if !WhatsNew.unread().isEmpty {
            whatsNewWindowController.show()
        }
    }
    // Observe only narrow, rarely-changing state here. Observing the full
    // view model (which republishes ~16x/second for the meters) rebuilt the
    // whole `.commands` tree on every tick, making open submenus flicker.
    // PlatformInfo changes on connect; AutoEQManager drives the favorites menu.
    @ObservedObject private var platform = PlatformInfo.shared
    @ObservedObject private var linkStatus = AppState.shared.linkStatus
    @ObservedObject private var autoEQ = AutoEQManager.shared

    /// Whether the menu bar item is present.  The scene inserts and removes
    /// the item from this; the controller and the settings page write it.
    @AppStorage("showInMenuBar") private var showInMenuBar: Bool = false
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("DSPi Console", id: "main") {
            MainWindowRoot(vm: AppState.shared.viewModel)
                .environmentObject(matrixMixerWindowController)
                .environmentObject(loudnessWindowController)
                .environmentObject(crossfeedWindowController)
                .environmentObject(psybassWindowController)
                .environmentObject(subharmWindowController)
                .environmentObject(tubeWindowController)
                .environmentObject(upmixerWindowController)
                .environmentObject(spatializerWindowController)
                .environmentObject(levellerWindowController)
                .environmentObject(statsWindowController)
                .environmentObject(graphWindowController)
                .environmentObject(interruptMonitorWindowController)
                .environmentObject(spectrumWindowController)
                .environmentObject(firmwareUpdateWindowController)
                .environmentObject(whatsNewWindowController)
                .environmentObject(onboarding)
                .preferredColorScheme(.dark)
                .onAppear {
                    NSApp.appearance = NSAppearance(named: .darkAqua)
                    NSWindow.allowsAutomaticWindowTabbing = false
                    onboarding.evaluate(vm: AppState.shared.viewModel)
                    showReleaseNotesIfUnread()
                    // Restoring from the menu bar needs a window to show; if
                    // none exists yet, the controller asks the scene for one.
                    MenuBarController.shared.reopenMainWindow = { openWindow(id: "main") }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            // Restore the standard "Settings..." item (Cmd+,); the plain
            // `Window` Settings scene no longer provides it automatically.
            SettingsCommand()

            // Window menu: hide to the menu bar and keep serving.
            CommandGroup(after: .windowArrangement) {
                Button("Minimise to Menu Bar") {
                    MenuBarController.shared.minimise()
                }
                .keyboardShortcut("m", modifiers: [.command, .option])
            }

            // Edit menu: standard pasteboard items, with Cmd+C / Cmd+V falling
            // through to the selected channel when no text field has focus.
            ChannelClipboardCommands()

            // Customize the standard "About DSPi Console" window. The panel
            // renders the bundle's name + version (CFBundleShortVersionString =
            // MARKETING_VERSION) automatically; we supply the credits string so
            // it shows our sign-off.
            CommandGroup(replacing: .appInfo) {
                Button("About DSPi Console") {
                    let credits = NSAttributedString(
                        string: "Made with love by Weeb Labs",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                            .foregroundColor: NSColor.secondaryLabelColor,
                            .paragraphStyle: {
                                let style = NSMutableParagraphStyle()
                                style.alignment = .center
                                return style
                            }()
                        ]
                    )
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [
                        .credits: credits
                    ])
                }

                Button("Check for Updates...") {
                    AppUpdateChecker.shared.checkInteractively()
                }
            }

            // Add to native File menu
            // Disabled while first-time setup is running.  Every one of these
            // opens a window that is useless before a device is configured, and
            // several show their own "no device" state, which is exactly what
            // the wizard exists to spare a new user.  Help, Settings, About and
            // Quit stay live, so nobody is trapped.
            CommandGroup(after: .newItem) {
                // Disabled during first-time setup: each opens a window
                // that is useless before a device is configured.  Group,
                // not the CommandGroup itself, because a command group is
                // not a View and carries no .disabled.
                Group {
                Divider()

                Button("Import Filters...") {
                    FileMenuActions.importFilters()
                }
                .keyboardShortcut("i", modifiers: .command)

                Button("Export Filters...") {
                    FileMenuActions.exportFilters()
                }
                .keyboardShortcut("e", modifiers: .command)

                Divider()

                // No shortcuts: Cmd+Shift+I and Cmd+Shift+E are already spoken
                // for by the Tools menu windows.
                Button("Import Device Configuration...") {
                    FileMenuActions.importConfiguration()
                }

                Button("Export Device Configuration...") {
                    FileMenuActions.exportConfiguration()
                }

                Divider()

                Button("Save Master Volume") {
                    FileMenuActions.saveMasterVolume()
                }

                Button("Save Output Configuration") {
                    FileMenuActions.saveOutputConfig()
                }
                }
                .disabled(onboarding.shouldTakeOverMainWindow())
            }

            // AutoEQ Menu
            CommandMenu("AutoEQ") {
                // Disabled during first-time setup: each opens a window
                // that is useless before a device is configured.  Group,
                // not the CommandGroup itself, because a command group is
                // not a View and carries no .disabled.
                Group {
                Button("Browse Profiles...") {
                    autoEQBrowserController.show()
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])

                Menu("Favorite Profiles") {
                    ForEach(AutoEQManager.shared.favoriteProfiles) { entry in
                        Button("\(entry.manufacturer) \(entry.model)") {
                            AutoEQManager.shared.applyProfile(entry)
                        }
                    }

                    if AutoEQManager.shared.favoriteProfiles.isEmpty {
                        Text("No favorites yet")
                            .foregroundColor(.secondary)
                    }

                    Divider()

                    Button("Clear Favorites") {
                        AutoEQManager.shared.clearFavorites()
                    }
                    .disabled(AutoEQManager.shared.favoriteProfiles.isEmpty)
                }

                Divider()

                Button("Update Database...") {
                    AutoEQMenuActions.updateDatabase()
                }
                }
                .disabled(onboarding.shouldTakeOverMainWindow())
            }

            // Tools Menu
            CommandMenu("Tools") {
                // Disabled during first-time setup: each opens a window
                // that is useless before a device is configured.  Group,
                // not the CommandGroup itself, because a command group is
                // not a View and carries no .disabled.
                Group {
                Button("Commit Parameters...") {
                    ToolsMenuActions.commitParameters()
                }

                Button("Revert to Saved...") {
                    ToolsMenuActions.revertToSaved()
                }

                Button("Factory Reset...") {
                    ToolsMenuActions.factoryReset()
                }
                .disabled(!linkStatus.isAvailable(VC.STORE.FACTORY_RESET, set: true))
                .help(linkStatus.isAvailable(VC.STORE.FACTORY_RESET, set: true) ? "" : DeviceLinkStatus.wiredOnlyHelp)

                // STM32H723 firmware cannot self-reboot into a USB bootloader
                // — there's no UF2 path on that platform, so hide the entry
                // entirely rather than show a non-functional menu item.
                if platform.name != "STM32H723" {
                    Divider()

                    Button("Firmware Update...") {
                        firmwareUpdateWindowController.show(vm: AppState.shared.viewModel)
                    }
                }

                Divider()

                Button("Matrix Mixer...") {
                    matrixMixerWindowController.toggle()
                }
                .keyboardShortcut("M", modifiers: [.command, .shift])

                Button("Loudness Compensation...") {
                    loudnessWindowController.show(vm: AppState.shared.viewModel)
                }
                .keyboardShortcut("L", modifiers: [.command, .shift])

                Button("Headphone Crossfeed...") {
                    crossfeedWindowController.show(vm: AppState.shared.viewModel)
                }
                .keyboardShortcut("X", modifiers: [.command, .shift])

                Button("Psychoacoustic Bass...") {
                    psybassWindowController.show(vm: AppState.shared.viewModel)
                }
                .keyboardShortcut("P", modifiers: [.command, .shift])

                Button("Subharmonic Synthesizer...") {
                    subharmWindowController.show(vm: AppState.shared.viewModel)
                }
                .keyboardShortcut("S", modifiers: [.command, .shift])

                Button("Tube Modeller...") {
                    tubeWindowController.show(vm: AppState.shared.viewModel)
                }
                .keyboardShortcut("D", modifiers: [.command, .shift])

                Button("Stereo Upmixer...") {
                    upmixerWindowController.show(vm: AppState.shared.viewModel)
                }
                .keyboardShortcut("U", modifiers: [.command, .shift])

                Button("Stereo Spatializer...") {
                    spatializerWindowController.show(vm: AppState.shared.viewModel)
                }
                .keyboardShortcut("R", modifiers: [.command, .shift])

                Button("Volume Leveller...") {
                    levellerWindowController.show(vm: AppState.shared.viewModel)
                }
                .keyboardShortcut("V", modifiers: [.command, .shift])

                Button("Signal Generator...") {
                    testSignalsWindowController.show(vm: AppState.shared.viewModel)
                }
                .keyboardShortcut("G", modifiers: [.command, .shift])

                Button("Spectrum Analyser...") {
                    spectrumWindowController.show(vm: AppState.shared.viewModel)
                }
                .keyboardShortcut("A", modifiers: [.command, .shift])

                Button("Stats for nerbs") {
                    // specific method depends on your controller's API (e.g., show, open)
                    // Through the hub, never the raw USBDevice: the hub only
                    // attaches a board once its protocol is known.
                    statsWindowController.show(transport: AppState.shared.transport)
                }
                .keyboardShortcut("T", modifiers: [.command, .shift])

                Divider()

                Button("Interrupt Monitor...") {
                    interruptMonitorWindowController.show()
                }
                .keyboardShortcut("I", modifiers: [.command, .shift])
                }
                .disabled(onboarding.shouldTakeOverMainWindow())
            }

            // Users look in Help.  Replacing the group drops the stock
            // "DSPi Console Help" item, which pointed at a help book we do
            // not ship and opened an error sheet.
            CommandGroup(replacing: .help) {
                Button("Getting Started...") {
                    onboarding.requestSetup()
                }

                // Asked for outright, so it runs rather than being offered.
                // Hidden entirely while the post-setup half is switched off,
                // rather than left as a menu item that does nothing.
                if OnboardingCoordinator.postSetupOnboardingEnabled {
                    Button("Replay the Basics Tour") {
                        onboarding.replayBasics()
                        onboarding.startBasicsTour(vm: AppState.shared.viewModel)
                    }
                    // The wizard replaces the console, and the tour's overlay
                    // lives on the console: running both at once strands the
                    // tour off screen with no way to dismiss it.
                    .disabled(onboarding.shouldTakeOverMainWindow())
                }

                Divider()

                Button("What's New in DSPi Console") {
                    whatsNewWindowController.show()
                }

                Divider()

                Button("DSPi Console on GitHub") {
                    if let url = URL(string: "https://github.com/WeebLabs/DSPi-Console") {
                        NSWorkspace.shared.open(url)
                    }
                }

                Button("DSPi Firmware on GitHub") {
                    if let url = URL(string: "https://github.com/WeebLabs/DSPi") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }

        // A plain `Window` scene rather than a `Settings` scene, so the window
        // is user-resizable. Appearance is unchanged: `SettingsWindowConfigurator`
        // styles the NSWindow (compact, transparent title bar) identically, and
        // the standard "Settings..." menu item (Cmd+,) is restored by
        // `SettingsCommand` in `.commands` below.
        Window("Settings", id: "settings") {
            SettingsView()
                // The Advanced page's developer section reads this.  A scene
                // is its own environment root, so without this the panel
                // traps the moment it appears.
                .environmentObject(onboarding)
        }
        // `.contentMinSize` uses the content's size as the *minimum* while
        // letting the user grow the window (unlike `.contentSize`, which pins
        // min == max and blocks resizing). The detail column grows to fill.
        .windowResizability(.contentMinSize)
        // The old `Settings` scene opened centered; preserve that.
        .defaultPosition(.center)

        // The gateway's menu bar presence.  Inserted only when the preference
        // is on; the controller flips it on when minimising.
        MenuBarExtra(isInserted: $showInMenuBar) {
            MenuBarMenu()
        } label: {
            MenuBarLabel()
        }
        .menuBarExtraStyle(.menu)
    }
}
