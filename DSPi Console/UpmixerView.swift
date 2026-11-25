import SwiftUI

// MARK: - Stereo Upmixer Window Controller

/// Hosts the upmixer panel in its own window and toggles `statusPolling` so the
/// shared poll timer fetches UpmixStatus only while the window is visible.
class UpmixerWindowController: NSObject, ObservableObject {
    private var window: NSWindow?
    private weak var vm: DSPViewModel?
    @Published var isVisible: Bool = false

    func show(vm: DSPViewModel) {
        self.vm = vm
        if window == nil {
            let view = UpmixerView(vm: vm, upmix: vm.upmix, controller: self).onboardingHint("upmixer")

            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window?.title = "Stereo Upmixer"
            let hosting = NSHostingView(rootView: view)
            // The window's size limits are set in `fit`, not derived from the
            // tree: left at its defaults the hosting view re-measures the
            // whole tree for them on every display cycle, which is most of
            // what a meter reading or a drag used to cost in this window.
            hosting.sizingOptions = []
            window?.contentView = hosting
            window?.isReleasedWhenClosed = false
            window?.delegate = self
            window?.contentMinSize = NSSize(width: Self.minWidth, height: 480)
        }

        // Pull a fresh config so the panel reflects the device (bulk fetch also
        // keeps it current, but this covers opening without a reconnect).
        vm.upmix.statusPolling = true
        DispatchQueue.global(qos: .userInitiated).async { vm.fetchUpmixConfig() }

        window?.center()
        window?.makeKeyAndOrderFront(nil)
        isVisible = true
    }

    func hide() {
        window?.orderOut(nil)
        vm?.upmix.statusPolling = false
        isVisible = false
    }

    static let minWidth: CGFloat = 960

    /// Sizes the window to its content's height, keeping the top edge where it
    /// was, so the whole panel shows without scrolling; only the width is free.
    func fit(contentHeight: CGFloat) {
        guard let window, contentHeight > 0 else { return }
        let height = ceil(contentHeight)
        window.contentMinSize = NSSize(width: Self.minWidth, height: height)
        window.contentMaxSize = NSSize(width: 1400, height: height)
        let current = window.contentRect(forFrameRect: window.frame).size
        guard abs(current.height - height) > 0.5 else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: current.width, height: height)))
        frame.origin.x = window.frame.origin.x
        frame.origin.y = window.frame.maxY - frame.height
        window.setFrame(frame, display: true, animate: false)
    }
}

extension UpmixerWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        vm?.upmix.statusPolling = false
        isVisible = false
    }
}

private struct UpmixContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Generated channel presentation

/// Colours and room positions for the seven generated channels. The angles
/// are the usual ITU-style placements; the names stay role-neutral because the
/// source pair can be any two inputs.
enum UpmixGen {
    static let colors: [Color] = [
        Color(red: 0.32, green: 0.62, blue: 1.00),   // A'
        Color(red: 0.97, green: 0.38, blue: 0.42),   // B'
        Color(red: 0.26, green: 0.82, blue: 0.52),   // C
        Color(red: 0.66, green: 0.50, blue: 1.00),   // SA
        Color(red: 0.95, green: 0.46, blue: 0.80),   // SB
        Color(red: 1.00, green: 0.64, blue: 0.26),   // BA
        Color(red: 0.98, green: 0.82, blue: 0.28),   // BB
    ]
    /// Degrees clockwise from straight ahead.
    static let angles: [Double] = [-30, 30, 0, -100, 100, -145, 145]

    static func help(_ g: Int) -> String {
        switch g {
        case UPMIX_GEN_A: return "Source A with the centre taken out (or left in, by Centre Width)."
        case UPMIX_GEN_B: return "Source B with the centre taken out (or left in, by Centre Width)."
        case UPMIX_GEN_C: return "What A and B have in common: voices and anything panned to the middle. It can reach +3 dBFS, so -3 dB is a safe trim."
        case UPMIX_GEN_SA: return "Ambience for the A side: the difference signal, delayed, band-limited and decorrelated."
        case UPMIX_GEN_SB: return "Ambience for the B side."
        case UPMIX_GEN_BA: return "A later tap of the ambience for a rear speaker on the A side. Runs only while routed."
        default: return "A later tap of the ambience for a rear speaker on the B side. Runs only while routed."
        }
    }

    /// Whether `g` is silent because its engine is off in `p`.
    static func silent(_ g: Int, in p: UpmixProfile) -> Bool {
        (g == UPMIX_GEN_C && p.centerMode == UPMIX_CENTER_MODE_OFF)
            || (g >= UPMIX_GEN_SA && p.surroundMode == UPMIX_SURROUND_MODE_OFF)
    }
}

// MARK: - Layouts (v2 spec §9)

/// A named use case that fills one profile. Output numbers follow the common
/// 8-channel order (L R C LFE Ls Rs Lb Rb), so a layout lands on outputs 1-3
/// and 5-8 and leaves output 4 to the matrix sub feed.
private struct UpmixTemplate {
    let name: String
    let detail: String
    let build: (UpmixProfile) -> UpmixProfile

    static func route(_ outputs: [Int], trim: Float = 0) -> UpmixRoute {
        UpmixRoute(outMask: outputs.reduce(0) { $0 | UInt16(1) << $1 }, trimQ1: UpmixRoute.q1(fromDB: trim))
    }

    /// Starts from the profile's own tuning and sets what the use case needs.
    static func base(_ p: UpmixProfile, centre: Int, surround: Int) -> UpmixProfile {
        var q = p
        q.enabled = true
        q.srcA = 0; q.srcB = 1
        q.activeCounts = 0x01
        q.centerMode = centre
        q.surroundMode = surround
        q.routes = [UpmixRoute](repeating: UpmixRoute(), count: UPMIX_NUM_GEN)
        return q
    }

    /// True when `p` is this layout: same sources, engines and routes. The
    /// tuning is free, so adjusting a slider keeps the layout selected.
    func matches(_ p: UpmixProfile) -> Bool {
        let t = build(p)
        return t.routes == p.routes && t.srcA == p.srcA && t.srcB == p.srcB
            && t.centerMode == p.centerMode && t.surroundMode == p.surroundMode
    }

    /// Which generated channels the layout routes, for its icon.
    var routedChannels: Set<Int> {
        let p = build(UpmixProfile())
        return Set((0..<UPMIX_NUM_GEN).filter { p.routes[$0].outMask != 0 })
    }

    static let all: [UpmixTemplate] = [
        UpmixTemplate(name: "3.0",
                      detail: "Left, centre and right: fronts on outputs 1-2, centre on output 3. Stereo input only.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_OFF)
            q.routes[UPMIX_GEN_A] = route([0]); q.routes[UPMIX_GEN_B] = route([1])
            q.routes[UPMIX_GEN_C] = route([2], trim: -3)
            return q
        },
        UpmixTemplate(name: "5.0",
                      detail: "Adds side ambience on outputs 5-6. Keep the sub on the matrix (L+R) on output 4.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_ADAPTIVE)
            q.routes[UPMIX_GEN_A] = route([0]); q.routes[UPMIX_GEN_B] = route([1])
            q.routes[UPMIX_GEN_C] = route([2], trim: -3)
            q.routes[UPMIX_GEN_SA] = route([4]); q.routes[UPMIX_GEN_SB] = route([5])
            return q
        },
        UpmixTemplate(name: "7.0",
                      detail: "Adds back ambience on outputs 7-8. More back distance comes from those outputs' delay.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_ADAPTIVE)
            q.routes[UPMIX_GEN_A] = route([0]); q.routes[UPMIX_GEN_B] = route([1])
            q.routes[UPMIX_GEN_C] = route([2], trim: -3)
            q.routes[UPMIX_GEN_SA] = route([4]); q.routes[UPMIX_GEN_SB] = route([5])
            q.routes[UPMIX_GEN_BA] = route([6]); q.routes[UPMIX_GEN_BB] = route([7])
            return q
        },
        UpmixTemplate(name: "5.1 to 7.1",
                      detail: "Works on the surround pair (inputs 5-6) of a 6 or 8-channel stream: sides on outputs 5-6, a back centre on outputs 7-8.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_OFF)
            q.srcA = 4; q.srcB = 5
            q.activeCounts = 0x0C
            q.routes[UPMIX_GEN_A] = route([4]); q.routes[UPMIX_GEN_B] = route([5])
            q.routes[UPMIX_GEN_C] = route([6, 7], trim: -3)
            return q
        },
        UpmixTemplate(name: "Centre Fill",
                      detail: "The extracted centre alone on output 3, for a fill or centre-only speaker. Fronts stay on the matrix.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_OFF)
            q.centerWidthPct = 100
            q.routes[UPMIX_GEN_C] = route([2], trim: -3)
            return q
        },
        UpmixTemplate(name: "Dialogue",
                      detail: "Fronts on outputs 1-2 with the centre added back underneath and a presence lift, so voices come forward.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_OFF)
            q.centerWidthPct = 100
            q.presenceDB = 3
            q.routes[UPMIX_GEN_A] = route([0]); q.routes[UPMIX_GEN_B] = route([1])
            q.routes[UPMIX_GEN_C] = route([0, 1], trim: -9)
            return q
        },
        UpmixTemplate(name: "Vocal Cut",
                      detail: "Removes the centre from outputs 1-2 and discards it (karaoke-style).") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_OFF)
            q.centerWidthPct = 0
            q.strengthPct = 100
            q.routes[UPMIX_GEN_A] = route([0]); q.routes[UPMIX_GEN_B] = route([1])
            return q
        },
    ]
}

// MARK: - Stereo Upmixer View

/// The upmixer, laid out around what a user decides: which speakers they have
/// (a layout, or a click on a speaker in the room to choose its outputs), what
/// feeds it, and how the two engines that make the new channels sound.
struct UpmixerView: View {
    @ObservedObject var vm: DSPViewModel
    /// Observed separately from `vm` so a slider drag invalidates this
    /// window and nothing else; see ToolParameters.swift.
    @ObservedObject var upmix: UpmixParameters
    @ObservedObject var controller: UpmixerWindowController
    /// The profile on screen. UI state only: which profile runs is the device's
    /// decision (lowest enabled profile serving the input count).
    @State private var selected = 0
    /// 0 = Centre, 1 = Ambience. Remembered across launches.
    @AppStorage("upmixerEngineTab") private var engineTab = 0

    private var supported: Bool { vm.firmwareSupportsUpmixer }
    private var profile: UpmixProfile { upmix.profiles[selected] }
    private var connected: Bool { vm.isDeviceConnected }
    private var centreOff: Bool { profile.centerMode == UPMIX_CENTER_MODE_OFF }
    private var centreAdaptive: Bool { profile.centerMode == UPMIX_CENTER_MODE_ADAPTIVE }
    private var surroundOn: Bool { profile.surroundMode != UPMIX_SURROUND_MODE_OFF }
    private var backRouted: Bool { profile.routes[UPMIX_GEN_BA].outMask | profile.routes[UPMIX_GEN_BB].outMask != 0 }
    private var outputCount: Int { vm.numOutputChannels }
    private var inputCount: Int { vm.firmwareSupportsUpmixer ? MAX_MATRIX_INPUTS : BASE_MATRIX_INPUTS }

    private func outputName(_ o: Int) -> String {
        let ch = vm.eqChannel(forOutput: o)
        return ch < vm.channelNames.count ? vm.channelNames[ch] : "Out \(o + 1)"
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()
            if supported {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 12) {
                        layoutSection
                        roomSection
                    }
                    .toolColumn()

                    Divider()

                    VStack(alignment: .leading, spacing: 14) {
                        inputSection
                        Divider()
                        engineSection
                        warnings
                    }
                    .toolColumn()
                    .frame(width: 380)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 16)
            } else {
                unsupportedNote
            }
        }
        .background(GeometryReader { geo in
            Color.clear.preference(key: UpmixContentHeightKey.self, value: geo.size.height)
        })
        .onPreferenceChange(UpmixContentHeightKey.self) { controller.fit(contentHeight: $0) }
        .frame(minWidth: UpmixerWindowController.minWidth, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(systemName: "hifispeaker.2")
                .font(.system(size: 22))
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("Stereo Upmixer")
                    .font(.system(size: 14, weight: .semibold))
                Text("Turns a stereo pair into centre and surround speakers. Pick a layout, then click any speaker to choose its outputs.")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 12)

            if supported {
                HStack(spacing: 6) {
                    ForEach(0..<UPMIX_NUM_PROFILES, id: \.self) { p in profileTab(p) }
                }
                .help("Two complete setups share the engine, for example one for stereo input and one for a 5.1 stream. The lowest enabled profile that serves the active input runs.")
            }

            Toggle("", isOn: Binding(
                get: { profile.enabled },
                set: { vm.setUpmixEnabled($0, profile: selected) }
            ))
            .toggleStyle(.switch)
            .disabled(!connected || !supported)
            .help("Turn profile \(selected + 1) on or off")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func profileTab(_ p: Int) -> some View {
        let pr = upmix.profiles[p]
        let on = selected == p
        let running = upmix.telemetry.active && upmix.telemetry.activeProfile == p
        return Button { selected = p } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(running ? Color.green : (pr.enabled ? Color.accentColor : Color.secondary.opacity(0.4)))
                        .frame(width: 6, height: 6)
                    Text("Profile \(p + 1)")
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(pr.enabled ? PresetSnapshot.upmixCountsText(pr.activeCounts) + " input" : "Off")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
                    .padding(.leading, 11)
            }
            .frame(width: 92, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(on ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(on ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.08), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var unsupportedNote: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28))
                .foregroundColor(.secondary)
            Text("Requires an RP2350 device with firmware wire format V35 or newer.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("The upmixer runs at 48 kHz or below.")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .frame(height: 300)
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.secondary)
    }

    private func note(_ s: String, warning: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: warning ? "exclamationmark.triangle.fill" : "info.circle")
                .font(.system(size: 9))
                .foregroundColor(warning ? .orange : .secondary)
            Text(s)
                .font(.system(size: 9))
                .foregroundColor(warning ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Shows one of two same-slot views while keeping both laid out, so
    /// switching neither rebuilds the controls nor changes the window height.
    private func oneOf<A: View, B: View>(_ showFirst: Bool, _ a: A, _ b: B) -> some View {
        ZStack(alignment: .topLeading) {
            a.opacity(showFirst ? 1 : 0).allowsHitTesting(showFirst).accessibilityHidden(!showFirst)
            b.opacity(showFirst ? 0 : 1).allowsHitTesting(!showFirst).accessibilityHidden(showFirst)
        }
    }

    // MARK: - Layout

    private var layoutSection: some View {
        let current = UpmixTemplate.all.firstIndex { $0.matches(profile) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("SPEAKER LAYOUT")
                Spacer()
                if current == nil && profile.routedMask != 0 {
                    Text("Custom")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                }
                Button("Clear") {
                    for g in 0..<UPMIX_NUM_GEN where profile.routes[g] != UpmixRoute() {
                        vm.setUpmixRoute(g, UpmixRoute(), profile: selected)
                    }
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .disabled(!connected || profile.routedMask == 0)
                .help("Unassign every speaker in this profile")
            }
            HStack(spacing: 6) {
                ForEach(UpmixTemplate.all.indices, id: \.self) { i in
                    layoutCard(UpmixTemplate.all[i], on: current == i)
                }
            }
        }
    }

    private func layoutCard(_ t: UpmixTemplate, on: Bool) -> some View {
        Button { vm.applyUpmixProfile(t.build(profile), profile: selected) } label: {
            VStack(spacing: 4) {
                LayoutIcon(routed: t.routedChannels)
                    .frame(width: 46, height: 30)
                Text(t.name)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(on ? .white : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color.accentColor : Color.secondary.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(on ? 0 : 0.08), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!connected)
        .help(t.detail + " Routing assumes the output order L R C LFE Ls Rs Lb Rb.")
        .animation(.easeInOut(duration: 0.15), value: on)
    }

    // MARK: - Room

    private var roomSection: some View {
        LiveGraphHost(flexibleHeight: true) {
            UpmixRoomPane(profile: profile, profileIndex: selected,
                          outputNames: (0..<outputCount).map(outputName),
                          outputEnabled: (0..<outputCount).map { vm.outputEnabled.indices.contains($0) && vm.outputEnabled[$0] },
                          connected: connected, inputCount: vm.effectiveInputChannels,
                          sourceNames: (vm.inputChannelName(profile.srcA), vm.inputChannelName(profile.srcB)),
                          setRoute: { [selected] g, r in vm.setUpmixRoute(g, r, profile: selected) },
                          telemetry: upmix.telemetry)
        }
        .frame(height: UpmixRoomPane.height)
    }

    // MARK: - Input

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("INPUT")
            HStack(spacing: 10) {
                sourcePicker("Source A", value: profile.srcA) { vm.setUpmixSourceA($0, profile: selected) }
                sourcePicker("Source B", value: profile.srcB) { vm.setUpmixSourceB($0, profile: selected) }
            }
            HStack(spacing: 6) {
                Text("Runs on")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 56, alignment: .leading)
                ForEach(0..<4, id: \.self) { k in
                    let on = profile.activeCounts & (UInt8(1) << k) != 0
                    countChip(k, on: on)
                }
                Text("ch input")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func sourcePicker(_ title: String, value: Int, set: @escaping (Int) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(.secondary)
            Picker("", selection: Binding(get: { value }, set: set)) {
                ForEach(0..<inputCount, id: \.self) { i in
                    Text("\(i + 1): \(vm.inputChannelName(i))").tag(i)
                }
            }
            .labelsHidden()
            .disabled(!connected)
        }
        .frame(maxWidth: .infinity)
    }

    private func countChip(_ k: Int, on: Bool) -> some View {
        Button { vm.setUpmixActiveCounts(profile.activeCounts ^ (UInt8(1) << k), profile: selected) } label: {
            Text("\(2 * (k + 1))")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .frame(width: 34, height: 22)
                .foregroundColor(on ? .white : .primary.opacity(0.6))
                .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color.accentColor : Color.secondary.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(on ? 0 : 0.08), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!connected)
        .help("Run this profile while the active input has \(2 * (k + 1)) channels. A stereo-to-surround profile should run on 2 only, so a real 5.1 stream keeps its own centre and surrounds.")
        .animation(.easeInOut(duration: 0.12), value: on)
    }

    // MARK: - Engines

    private var engineSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                engineTab(0, "Centre", color: UpmixGen.colors[UPMIX_GEN_C], mode: profile.centerMode == UPMIX_CENTER_MODE_OFF ? "Off" : modeName(profile.centerMode == UPMIX_CENTER_MODE_ADAPTIVE))
                engineTab(1, "Ambience", color: UpmixGen.colors[UPMIX_GEN_SA], mode: surroundOn ? modeName(profile.surroundMode == UPMIX_SURROUND_MODE_ADAPTIVE) : "Off")
            }
            oneOf(engineTab == 0, centreControls, ambienceControls)
        }
    }

    private func modeName(_ adaptive: Bool) -> String { adaptive ? "Logician" : "Sinner" }

    private func engineTab(_ i: Int, _ title: String, color: Color, mode: String) -> some View {
        let on = engineTab == i
        return Button { engineTab = i } label: {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(title).font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 4)
                Text(mode)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(on ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(on ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.08), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func modePicker(_ value: Int, off: Int, passive: Int, adaptive: Int, set: @escaping (Int) -> Void) -> some View {
        Picker("", selection: Binding(get: { value }, set: set)) {
            // Off is wire value 2 for the centre; the enum order is not the UI order.
            Text("Off").tag(off)
            Text("Sinner").tag(passive)
            Text("Logician").tag(adaptive)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(!connected)
    }

    private func modeBlurb(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 10))
            .foregroundColor(.secondary)
            .lineLimit(2, reservesSpace: true)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var centreBlurb: String {
        switch profile.centerMode {
        case UPMIX_CENTER_MODE_OFF: return "No centre channel; Front A and B are the sources unchanged."
        case UPMIX_CENTER_MODE_PASSIVE: return "Fixed passive matrix, C = 0.71 (A + B), like a Hafler box or the Schiit Syn."
        default: return "Steers on correlation: extracts the centre only while A and B agree, so wide material stays wide."
        }
    }

    private var ambienceBlurb: String {
        switch profile.surroundMode {
        case UPMIX_SURROUND_MODE_OFF: return "No ambience; the side and back speakers are silent."
        case UPMIX_SURROUND_MODE_PASSIVE: return "Fixed difference signal (A - B), delayed and band-limited: the classic passive surround."
        default: return "A Pro Logic II-style decoder steers the ambience between the sides as the mix moves."
        }
    }

    private var centreControls: some View {
        let on = !centreOff
        return VStack(alignment: .leading, spacing: 10) {
            modePicker(profile.centerMode, off: UPMIX_CENTER_MODE_OFF, passive: UPMIX_CENTER_MODE_PASSIVE,
                       adaptive: UPMIX_CENTER_MODE_ADAPTIVE) { vm.setUpmixCenterMode($0, profile: selected) }
            modeBlurb(centreBlurb)
            paramRow(title: "Strength", unit: "%", value: profile.strengthPct, range: 0...100,
                     maxDecimals: 0, scrollStep: 1, liveIndex: UPMIX_PARAM_STRENGTH, enabled: on,
                     help: "Centre extraction strength; scales both C and how much centre is removed from A and B. In Sinner mode this is the fixed centre gain.",
                     set: { vm.setUpmixStrength($0, profile: selected) })
            paramRow(title: "Centre Width", unit: "%", value: profile.centerWidthPct, range: 0...100,
                     maxDecimals: 0, scrollStep: 1, liveIndex: UPMIX_PARAM_CENTER_WIDTH, enabled: on,
                     help: "How much extracted centre stays in Front A and B. 0 = full removal (a discrete centre); 100 = A and B untouched.",
                     set: { vm.setUpmixCenterWidth($0, profile: selected) })
            paramRow(title: "Presence", unit: "dB", value: profile.presenceDB, range: -12...12,
                     maxDecimals: 1, scrollStep: 0.5, liveIndex: UPMIX_PARAM_PRESENCE, enabled: on,
                     help: "Voice presence bell at 3 kHz (Q 0.6) on C. Positive brings voices forward. Stored in 0.5 dB steps.",
                     set: { vm.setUpmixPresence($0, profile: selected) })
            steeringControls
        }
    }

    /// Logician-only controls, shown as a pair of compact columns so the tab
    /// stays short; dimmed in the other modes rather than hidden, so the panel
    /// keeps its height.
    private var steeringControls: some View {
        let on = centreAdaptive
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("STEERING")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.secondary)
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
                Text(on ? "Logician" : "Logician only")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 10) {
                    paramRow(title: "Threshold", unit: "%", value: profile.thresholdPct, range: 0...95,
                             maxDecimals: 0, scrollStep: 1, liveIndex: UPMIX_PARAM_THRESHOLD, enabled: on,
                             help: "Correlation gate. Below it nothing is extracted; above it extraction scales up to full.",
                             set: { vm.setUpmixThreshold($0, profile: selected) })
                    paramRow(title: "Attack", unit: "ms", value: profile.attackMs, range: 1...500,
                             maxDecimals: 0, scrollStep: 1, liveIndex: UPMIX_PARAM_ATTACK, enabled: on,
                             help: "Centre gain rise time.",
                             set: { vm.setUpmixAttack($0, profile: selected) })
                }
                VStack(spacing: 10) {
                    paramRow(title: "Detector HPF", unit: "Hz", value: profile.detectorHpfHz, range: 20...1000,
                             maxDecimals: 0, scrollStep: 5, liveIndex: UPMIX_PARAM_DET_HPF, enabled: on,
                             help: "Bass below this is ignored by the steering detector (the audio is not filtered), so bass does not pump the centre.",
                             set: { vm.setUpmixDetectorHpf($0, profile: selected) })
                    paramRow(title: "Release", unit: "ms", value: profile.releaseMs, range: 5...2000,
                             maxDecimals: 0, scrollStep: 5, liveIndex: UPMIX_PARAM_RELEASE, enabled: on,
                             help: "Centre gain fall time.",
                             set: { vm.setUpmixRelease($0, profile: selected) })
                }
            }
            .opacity(on ? 1 : 0.45)
        }
    }

    private var ambienceControls: some View {
        let on = surroundOn
        return VStack(alignment: .leading, spacing: 10) {
            modePicker(profile.surroundMode, off: UPMIX_SURROUND_MODE_OFF, passive: UPMIX_SURROUND_MODE_PASSIVE,
                       adaptive: UPMIX_SURROUND_MODE_ADAPTIVE) { vm.setUpmixSurroundMode($0, profile: selected) }
            modeBlurb(ambienceBlurb)
            paramRow(title: "Delay", unit: "ms", value: profile.surroundDelayMs, range: 0...20,
                     maxDecimals: 1, scrollStep: 0.5, liveIndex: UPMIX_PARAM_SUR_DELAY, enabled: on,
                     help: "Haas delay on the side pair, so the ambience never pulls the image backwards. Roughly 1 ms per foot of extra distance.",
                     set: { vm.setUpmixSurroundDelay($0, profile: selected) })
            paramRow(title: "Decorrelation", unit: "%", value: profile.decorrPct, range: 0...100,
                     maxDecimals: 0, scrollStep: 1, liveIndex: UPMIX_PARAM_DECORR, enabled: on,
                     help: "Allpass decorrelator amount: higher makes the ambience more diffuse. 0 disables it.",
                     set: { vm.setUpmixDecorr($0, profile: selected) })
            paramRow(title: "Back Offset", unit: "ms", value: profile.backOffsetMs,
                     range: UPMIX_BACK_OFFSET_MIN...UPMIX_BACK_OFFSET_MAX,
                     maxDecimals: 1, scrollStep: 0.5, liveIndex: UPMIX_PARAM_BACK_OFFSET, enabled: on && backRouted,
                     help: "How much later the back pair arrives than the sides. Applies once a back speaker is assigned. The firmware caps the total back delay at about 21 ms; more distance comes from the back outputs' own delay.",
                     set: { vm.setUpmixBackOffset($0, profile: selected) })
            HStack(spacing: 6) {
                Text("BAND LIMIT")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.secondary)
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            }
            HStack(alignment: .top, spacing: 14) {
                paramRow(title: "High-pass", unit: "Hz", value: profile.surroundHpfHz, range: 20...2000,
                         maxDecimals: 0, scrollStep: 5, liveIndex: UPMIX_PARAM_SUR_HPF, enabled: on,
                         help: "Ambience high-pass, shared by sides and backs. Not an LFE crossover.",
                         set: { vm.setUpmixSurroundHpf($0, profile: selected) })
                paramRow(title: "Low-pass", unit: "Hz", value: profile.surroundLpfHz, range: 1000...20000,
                         maxDecimals: 0, scrollStep: 100, liveIndex: UPMIX_PARAM_SUR_LPF, enabled: on,
                         help: "Ambience low-pass. 7 kHz is the classic surround voicing; raise it for full-band ambience.",
                         set: { vm.setUpmixSurroundLpf($0, profile: selected) })
            }
        }
    }

    // MARK: - Warnings

    @ViewBuilder
    private var warnings: some View {
        let disabledTargets = (0..<outputCount).filter {
            profile.routedMask & (UInt16(1) << $0) != 0 && !(vm.outputEnabled.indices.contains($0) && vm.outputEnabled[$0])
        }
        let silentRouted = (0..<UPMIX_NUM_GEN).filter {
            profile.routes[$0].outMask != 0 && UpmixGen.silent($0, in: profile)
        }
        VStack(alignment: .leading, spacing: 6) {
            if profile.srcA == profile.srcB {
                note("Both sources are the same channel, so everything reads as centre.", warning: true)
            }
            if profile.enabled && profile.activeCounts == 0 {
                note("No input channel count is selected, so this profile never runs.", warning: true)
            }
            if upmix.countsOverlap {
                note("Both profiles serve \(PresetSnapshot.upmixCountsText(upmix.profiles[0].activeCounts & upmix.profiles[1].activeCounts)) input; profile 1 wins there.", warning: true)
            }
            if !silentRouted.isEmpty {
                note("\(silentRouted.map { UPMIX_GEN_NAMES[$0] }.joined(separator: ", ")) \(silentRouted.count > 1 ? "are" : "is") assigned but silent while \(silentRouted.contains(UPMIX_GEN_C) && silentRouted.count == 1 ? "the centre" : "its") engine is off.", warning: true)
            }
            if !disabledTargets.isEmpty {
                note("Output \(disabledTargets.map { "\($0 + 1)" }.joined(separator: ", ")) \(disabledTargets.count > 1 ? "are" : "is") disabled in the Matrix Mixer, so the speaker stays silent there.", warning: true)
            }
        }
    }

    // MARK: - Shared parameter row

    /// The commit closure clamps to the documented range so app state matches
    /// the firmware's silent clamping without a read-back.
    private func paramRow(title: String, unit: String, value: Float, range: ClosedRange<Float>,
                          maxDecimals: Int, scrollStep: Float, liveIndex: UInt16, enabled: Bool, help: String,
                          set: @escaping (Float) -> Void) -> some View {
        let p = selected
        return ParameterRow(
            title: title,
            unit: unit,
            value: value,
            range: range,
            scrollStep: scrollStep,
            maxDecimals: maxDecimals,
            fieldWidth: 64,
            isEnabled: connected && enabled,
            help: help,
            live: { vm.sendUpmixParamToDevice(liveIndex, $0.clamped(to: range), profile: p) },
            set: { set($0.clamped(to: range)) }
        )
        .opacity(enabled ? 1 : 0.5)
        // A profile switch must rebuild the rows, or a row would keep showing
        // the other profile's value until its next echo.
        .id("\(title)-\(p)")
    }
}

// MARK: - Layout icon

/// A tiny top-down room for a layout card: a dot per generated channel, lit in
/// its colour where the layout uses it.
private struct LayoutIcon: View {
    let routed: Set<Int>

    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height * 0.55)
            let rx = size.width * 0.42, ry = size.height * 0.42
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6)),
                     with: .color(.primary.opacity(0.45)))
            for g in 0..<UPMIX_NUM_GEN {
                let a = UpmixGen.angles[g] * .pi / 180
                let p = CGPoint(x: c.x + rx * CGFloat(sin(a)), y: c.y - ry * CGFloat(cos(a)))
                let on = routed.contains(g)
                let r: CGFloat = on ? 3.2 : 2.2
                let dot = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                if on {
                    ctx.fill(dot, with: .color(UpmixGen.colors[g]))
                } else {
                    ctx.stroke(dot, with: .color(.primary.opacity(0.25)), lineWidth: 0.8)
                }
            }
        }
    }
}

// MARK: - Room Pane

/// The room: the listener in the middle and a speaker at each generated
/// channel's place. An assigned speaker is lit in its colour, beams sound at
/// the listener and is labelled with its outputs; clicking any speaker opens
/// its assignment. While this profile runs each beam follows the channel's
/// live level, and the strip along the bottom shows the engine's state.
///
/// Lives in a `LiveGraphHost` and is the only view that observes
/// `UpmixTelemetry`, so a reading costs the layout of this pane alone.
private struct UpmixRoomPane: View {
    static let height: CGFloat = 400

    let profile: UpmixProfile
    let profileIndex: Int
    let outputNames: [String]
    let outputEnabled: [Bool]
    let connected: Bool
    let inputCount: Int
    let sourceNames: (String, String)
    let setRoute: (Int, UpmixRoute) -> Void
    @ObservedObject var telemetry: UpmixTelemetry

    @State private var editing: Int?

    private var live: Bool { telemetry.active && telemetry.activeProfile == profileIndex }

    /// Live level, 0 (-50 dBFS or below) to 1 (0 dBFS); 0 while not running.
    private func level(_ g: Int) -> CGFloat {
        guard live else { return 0 }
        return CGFloat(min(1, max(0, (20 * log10(max(telemetry.genPeak[g], 1e-5)) + 50) / 50)))
    }

    private struct Geo {
        let size: CGSize
        var centre: CGPoint { CGPoint(x: size.width / 2, y: size.height * 0.46) }
        var rx: CGFloat { min(size.width * 0.38, 230) }
        var ry: CGFloat { size.height * 0.355 }
        func point(_ g: Int, scale: CGFloat = 1) -> CGPoint {
            let a = UpmixGen.angles[g] * .pi / 180
            return CGPoint(x: centre.x + rx * scale * CGFloat(sin(a)), y: centre.y - ry * scale * CGFloat(cos(a)))
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let geo = Geo(size: proxy.size)
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(LinearGradient(colors: [Color(NSColor.controlBackgroundColor),
                                                  Color(NSColor.windowBackgroundColor).opacity(0.5)],
                                         startPoint: .top, endPoint: .bottom))

                Canvas { ctx, size in draw(ctx, Geo(size: size)) }

                ForEach(0..<UPMIX_NUM_GEN, id: \.self) { g in
                    speaker(g)
                        .position(geo.point(g))
                }

                overlays
                    .padding(10)

                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.primary.opacity(0.10), lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .frame(height: Self.height)
    }

    // MARK: Drawing

    private func draw(_ ctx: GraphicsContext, _ g: Geo) {
        // Range rings around the listener and a faint spoke to each place.
        for f in [0.38, 0.69, 1.0] as [CGFloat] {
            let r = CGRect(x: g.centre.x - g.rx * f, y: g.centre.y - g.ry * f, width: 2 * g.rx * f, height: 2 * g.ry * f)
            ctx.stroke(Path(ellipseIn: r), with: .color(.primary.opacity(f == 1 ? 0.09 : 0.05)),
                       style: StrokeStyle(lineWidth: 1, dash: f == 1 ? [3, 4] : []))
        }
        var spokes = Path()
        for gen in 0..<UPMIX_NUM_GEN {
            spokes.move(to: g.point(gen, scale: 0.18)); spokes.addLine(to: g.point(gen, scale: 0.9))
        }
        ctx.stroke(spokes, with: .color(.primary.opacity(0.04)), lineWidth: 1)

        // Beams from each assigned speaker to the listener.
        for gen in 0..<UPMIX_NUM_GEN where profile.routes[gen].outMask != 0 && !UpmixGen.silent(gen, in: profile) {
            let s = g.point(gen, scale: 0.9), h = g.centre
            let dx = h.x - s.x, dy = h.y - s.y
            let len = max(1, sqrt(dx * dx + dy * dy))
            let px = -dy / len, py = dx / len
            let beam = Path { p in
                p.move(to: CGPoint(x: s.x + px * 13, y: s.y + py * 13))
                p.addLine(to: CGPoint(x: h.x + px * 3, y: h.y + py * 3))
                p.addLine(to: CGPoint(x: h.x - px * 3, y: h.y - py * 3))
                p.addLine(to: CGPoint(x: s.x - px * 13, y: s.y - py * 13))
                p.closeSubpath()
            }
            let a = 0.16 + 0.42 * Double(level(gen))
            ctx.fill(beam, with: .linearGradient(Gradient(colors: [UpmixGen.colors[gen].opacity(a), UpmixGen.colors[gen].opacity(0)]),
                                                 startPoint: s, endPoint: h))
        }

        let head = StageGeometry(size: g.size, headY: g.centre.y / max(g.size.height, 1))
        StagePainter.listener(ctx, head, tint: .accentColor, headphones: false)
    }

    // MARK: Speakers

    private func outputsLabel(_ mask: UInt16) -> String {
        let outs = (0..<outputNames.count).filter { mask & (UInt16(1) << $0) != 0 }
        if outs.isEmpty { return "Not used" }
        if outs.count > 2 { return "Outputs " + outs.map { "\($0 + 1)" }.joined(separator: ",") }
        return outs.map { "\($0 + 1) \(outputNames[$0])" }.joined(separator: " + ")
    }

    private func speaker(_ g: Int) -> some View {
        let r = profile.routes[g]
        let routed = r.outMask != 0
        let silent = UpmixGen.silent(g, in: profile)
        let color = UpmixGen.colors[g]
        let angle = UpmixGen.angles[g]
        let below = cos(angle * .pi / 180) > -0.3
        let clip = live && telemetry.genClip & (1 << g) != 0
        let label = VStack(spacing: 1) {
            HStack(spacing: 4) {
                Text(UPMIX_GEN_NAMES[g])
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(routed ? color : .secondary)
                if r.invert {
                    Text("Ø").font(.system(size: 9, weight: .bold)).foregroundColor(.orange)
                }
                if r.trimQ1 != 0 && routed {
                    Text(String(format: "%+.1f", r.trimDB))
                        .font(.system(size: 8.5, weight: .medium).monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
            Text(silent && routed ? "Engine off" : outputsLabel(r.outMask))
                .font(.system(size: 8.5))
                .foregroundColor(routed && !silent ? .primary.opacity(0.75) : .secondary)
                .lineLimit(1)
        }
        .fixedSize()
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(NSColor.windowBackgroundColor).opacity(0.88)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke((routed ? color : Color.primary).opacity(routed ? 0.45 : 0.08), lineWidth: 1))

        return Button { editing = g } label: {
            RoomSpeaker(color: color, routed: routed, silent: silent, angle: angle, glow: level(g), clip: clip)
                .overlay(label.offset(y: below ? 36 : -36))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!connected)
        .help("\(UPMIX_GEN_NAMES[g]): \(UpmixGen.help(g)) Click to choose its outputs.")
        .popover(isPresented: Binding(get: { editing == g }, set: { if !$0 { editing = nil } }), arrowEdge: below ? .bottom : .top) {
            UpmixRouteEditor(gen: g, route: r, silent: silent, outputNames: outputNames,
                             outputEnabled: outputEnabled, sourceNames: sourceNames,
                             set: { setRoute(g, $0) })
        }
    }

    // MARK: Overlays

    private var overlays: some View {
        VStack {
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "cursorarrow.click")
                        .font(.system(size: 9))
                    Text("Click a speaker to choose its outputs")
                        .font(.system(size: 9.5))
                }
                .foregroundColor(.secondary)
                Spacer()
                sourceBadge
            }
            Spacer()
            statusStrip
        }
    }

    private var sourceBadge: some View {
        HStack(spacing: 4) {
            Text("From")
                .foregroundColor(.secondary)
            Text("\(sourceNames.0) + \(sourceNames.1)")
                .fontWeight(.semibold)
        }
        .font(.system(size: 9.5))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color(NSColor.windowBackgroundColor).opacity(0.85)))
        .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private var statusStrip: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: statusColor.opacity(0.8), radius: live ? 3 : 0)
                Text(statusText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(telemetry.active ? .primary : .secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if telemetry.active {
                miniGauge("Correlation", (telemetry.corr + 1) / 2, String(format: "%+.2f", telemetry.corr), .accentColor)
                if let p = telemetry.activeProfile, p == profileIndex, profile.centerMode != UPMIX_CENTER_MODE_OFF {
                    miniGauge("Centre", telemetry.centerGain, String(format: "%.0f%%", telemetry.centerGain * 100), UpmixGen.colors[UPMIX_GEN_C])
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(NSColor.windowBackgroundColor).opacity(0.85)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private func miniGauge(_ label: String, _ value: Float, _ display: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 9))
                .foregroundColor(.secondary)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule().fill(color)
                    .frame(width: max(0, min(1, CGFloat(value))) * 54)
                    .animation(.linear(duration: 0.06), value: value)
            }
            .frame(width: 54, height: 5)
            Text(display)
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
    }

    private var statusText: String {
        if !connected { return "No device connected" }
        if telemetry.active, let p = telemetry.activeProfile {
            return p == profileIndex ? "Running" : "Profile \(p + 1) is running"
        }
        switch telemetry.parkedReason {
        case UPMIX_PARKED_DISABLED:       return "Idle: both profiles are off"
        case UPMIX_PARKED_NO_PROFILE:     return "Idle: no profile serves \(inputCount)-channel input"
        case UPMIX_PARKED_RATE_TOO_HIGH:  return "Idle: sample rate above 48 kHz"
        case UPMIX_PARKED_NO_SOURCE:      return "Idle: a source channel is not in the input"
        case UPMIX_PARKED_FADING:         return "Fading out"
        case UPMIX_PARKED_NOTHING_ROUTED: return "Idle: no speaker is assigned"
        default:                          return "Idle"
        }
    }

    private var statusColor: Color {
        if !connected { return .secondary }
        if live { return .green }
        return telemetry.active ? .accentColor : .orange
    }
}

/// A cabinet seen from above, its baffle facing the listener (local +y). Lit
/// and shaded when assigned, a dashed outline when not; a glow follows the
/// live level and a red dot marks a clip.
private struct RoomSpeaker: View {
    let color: Color
    let routed: Bool
    let silent: Bool
    /// Degrees clockwise from straight ahead; the cabinet turns to face the
    /// listener, the marks on it stay upright.
    let angle: Double
    var glow: CGFloat = 0
    var clip = false

    var body: some View {
        ZStack {
            cabinet
                .frame(width: 24, height: 28)
                .rotationEffect(.degrees(angle))
            if !routed {
                Image(systemName: "plus")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(color.opacity(0.85))
            }
            if clip {
                Circle().fill(Color.red).frame(width: 7, height: 7)
                    .shadow(color: .red, radius: 3)
                    .offset(x: 13, y: -14)
            }
        }
        .frame(width: 28, height: 32)
        // A background, so the glow can spread without growing the speaker.
        .background(
            Circle()
                .fill(RadialGradient(colors: [color.opacity(routed && !silent ? 0.30 + 0.45 * glow : 0), color.opacity(0)],
                                     center: .center, startRadius: 4, endRadius: 22 + 14 * glow))
                .frame(width: 44 + 28 * glow, height: 44 + 28 * glow)
        )
    }

    @ViewBuilder
    private var cabinet: some View {
        if routed {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 5)
                    .fill(LinearGradient(colors: [Color(white: 0.46), Color(white: 0.20)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.18), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.35), radius: 3, y: 2)
                RoundedRectangle(cornerRadius: 2)
                    .fill(silent ? Color.secondary : color)
                    .frame(height: 5)
            }
            .opacity(silent ? 0.55 : 1)
        } else {
            RoundedRectangle(cornerRadius: 5)
                .fill(color.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 5)
                    .stroke(color.opacity(0.55), style: StrokeStyle(lineWidth: 1.1, dash: [3, 2.5])))
        }
    }
}

// MARK: - Route editor

/// The popover for one speaker: which outputs play it, its trim and polarity.
private struct UpmixRouteEditor: View {
    let gen: Int
    let route: UpmixRoute
    let silent: Bool
    let outputNames: [String]
    let outputEnabled: [Bool]
    let sourceNames: (String, String)
    let set: (UpmixRoute) -> Void

    private let columns = [GridItem(.adaptive(minimum: 92), spacing: 6)]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle().fill(UpmixGen.colors[gen]).frame(width: 10, height: 10)
                Text(UPMIX_GEN_NAMES[gen])
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if route.outMask != 0 {
                    Button("Not used") { set(UpmixRoute()) }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
            }
            Text(UpmixGen.help(gen))
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text("PLAYS ON")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.secondary)
                LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                    ForEach(outputNames.indices, id: \.self) { o in outputChip(o) }
                }
            }

            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text("Trim")
                        .font(.system(size: 11, weight: .medium))
                    CompactGainField(gain: Binding(
                        get: { route.trimDB },
                        set: { db in
                            var n = route
                            n.trimQ1 = UpmixRoute.q1(fromDB: db)
                            if n != route { set(n) }
                        }
                    ))
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.10)))
                    .help("0.5 dB steps, -40 to +6 dB")
                }
                Toggle("Invert polarity", isOn: Binding(
                    get: { route.invert },
                    set: { var n = route; n.invert = $0; set(n) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                Spacer()
            }
            .disabled(route.outMask == 0)
            .opacity(route.outMask == 0 ? 0.5 : 1)

            Divider()
            Text("On these outputs this speaker replaces \(sourceNames.0) and \(sourceNames.1) from the matrix; the matrix's other feeds still mix in. Leave those crosspoints in place: the output falls back to them whenever the upmixer is idle.\(silent ? " Its engine is off, so it is silent for now." : "")")
                .font(.system(size: 9))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 330)
    }

    private func outputChip(_ o: Int) -> some View {
        let on = route.outMask & (UInt16(1) << o) != 0
        let enabled = outputEnabled.indices.contains(o) && outputEnabled[o]
        let color = UpmixGen.colors[gen]
        return Button {
            var n = route
            n.outMask ^= UInt16(1) << o
            set(n)
        } label: {
            HStack(spacing: 5) {
                Text("\(o + 1)")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .frame(width: 14)
                Text(outputNames[o])
                    .font(.system(size: 10))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .foregroundColor(on ? .white : .primary.opacity(enabled ? 0.75 : 0.4))
            .background(RoundedRectangle(cornerRadius: 6).fill(on ? color : Color.secondary.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(on ? 0 : 0.08), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(enabled ? outputNames[o] : "\(outputNames[o]) is disabled in the Matrix Mixer")
    }
}
