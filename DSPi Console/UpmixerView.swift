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
            let view = UpmixerView(vm: vm, upmix: vm.upmix).onboardingHint("upmixer")

            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 940, height: 760),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window?.title = "Stereo Upmixer"
            let hosting = NSHostingView(rootView: view)
            // The window's size limits are set here, not derived from the
            // tree: left at its defaults the hosting view re-measures the
            // whole tree for them on every display cycle, which is most of
            // what a meter reading or a drag used to cost in this window.
            hosting.sizingOptions = []
            window?.contentView = hosting
            window?.isReleasedWhenClosed = false
            window?.delegate = self
            window?.contentMinSize = NSSize(width: 900, height: 480)
            window?.contentMaxSize = NSSize(width: 1200, height: 1400)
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
}

extension UpmixerWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        vm?.upmix.statusPolling = false
        isVisible = false
    }
}

// MARK: - Generated channel presentation

/// Colours and stage positions for the seven generated channels. The angles
/// are the usual ITU-style placements; the names stay role-neutral because the
/// source pair can be any two inputs.
enum UpmixGen {
    static let colors: [Color] = [
        Color(red: 0.25, green: 0.56, blue: 0.98),   // A'
        Color(red: 0.95, green: 0.33, blue: 0.36),   // B'
        Color(red: 0.24, green: 0.78, blue: 0.47),   // C
        Color(red: 0.62, green: 0.42, blue: 0.95),   // SA
        Color(red: 0.93, green: 0.42, blue: 0.75),   // SB
        Color(red: 0.98, green: 0.63, blue: 0.20),   // BA
        Color(red: 0.96, green: 0.80, blue: 0.22),   // BB
    ]
    /// Degrees clockwise from straight ahead.
    static let angles: [Double] = [-30, 30, 0, -100, 100, -145, 145]

    static func help(_ g: Int) -> String {
        switch g {
        case UPMIX_GEN_A: return "Source A after centre removal. Bit-exact when the centre engine is off or Centre Width is 100 %."
        case UPMIX_GEN_B: return "Source B after centre removal."
        case UPMIX_GEN_C: return "The extracted centre (what A and B have in common). It can reach +3 dBFS, so -3 dB is a safe trim."
        case UPMIX_GEN_SA: return "Side ambience, A side: the surround engine after band-limit, Haas delay and decorrelation."
        case UPMIX_GEN_SB: return "Side ambience, B side."
        case UPMIX_GEN_BA: return "Back ambience, A side: a later tap of the same ambience with its own decorrelator. Runs only while routed."
        default: return "Back ambience, B side."
        }
    }
}

// MARK: - Templates (v2 spec §9)

/// A named use case that fills one profile. Output numbers follow the common
/// 8-channel order (L R C LFE Ls Rs Lb Rb), so a template lands on outputs 1-3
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

    static let all: [UpmixTemplate] = [
        UpmixTemplate(name: "Stereo to 3.0 (LCR)",
                      detail: "Fronts on outputs 1-2, centre on output 3. Stereo input only.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_OFF)
            q.routes[UPMIX_GEN_A] = route([0]); q.routes[UPMIX_GEN_B] = route([1])
            q.routes[UPMIX_GEN_C] = route([2], trim: -3)
            return q
        },
        UpmixTemplate(name: "Stereo to 5.0",
                      detail: "Adds side ambience on outputs 5-6. Keep the sub on the matrix (L+R) on output 4.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_ADAPTIVE)
            q.routes[UPMIX_GEN_A] = route([0]); q.routes[UPMIX_GEN_B] = route([1])
            q.routes[UPMIX_GEN_C] = route([2], trim: -3)
            q.routes[UPMIX_GEN_SA] = route([4]); q.routes[UPMIX_GEN_SB] = route([5])
            return q
        },
        UpmixTemplate(name: "Stereo to 7.0",
                      detail: "Adds back ambience on outputs 7-8. More back distance comes from those outputs' delay.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_ADAPTIVE)
            q.routes[UPMIX_GEN_A] = route([0]); q.routes[UPMIX_GEN_B] = route([1])
            q.routes[UPMIX_GEN_C] = route([2], trim: -3)
            q.routes[UPMIX_GEN_SA] = route([4]); q.routes[UPMIX_GEN_SB] = route([5])
            q.routes[UPMIX_GEN_BA] = route([6]); q.routes[UPMIX_GEN_BB] = route([7])
            return q
        },
        UpmixTemplate(name: "5.1 source to 7.1",
                      detail: "Works on the surround pair (inputs 5-6) of a 6 or 8-channel stream: sides on outputs 5-6, a back centre on outputs 7-8.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_OFF)
            q.srcA = 4; q.srcB = 5
            q.activeCounts = 0x0C
            q.routes[UPMIX_GEN_A] = route([4]); q.routes[UPMIX_GEN_B] = route([5])
            q.routes[UPMIX_GEN_C] = route([6, 7], trim: -3)
            return q
        },
        UpmixTemplate(name: "Centre / mono fill",
                      detail: "The extracted centre alone on output 3, for a fill or centre-only speaker. Fronts stay on the matrix.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_OFF)
            q.centerWidthPct = 100
            q.routes[UPMIX_GEN_C] = route([2], trim: -3)
            return q
        },
        UpmixTemplate(name: "Dialogue lift",
                      detail: "Fronts untouched on outputs 1-2 with the centre added back underneath and a presence lift.") { p in
            var q = base(p, centre: UPMIX_CENTER_MODE_ADAPTIVE, surround: UPMIX_SURROUND_MODE_OFF)
            q.centerWidthPct = 100
            q.presenceDB = 3
            q.routes[UPMIX_GEN_A] = route([0]); q.routes[UPMIX_GEN_B] = route([1])
            q.routes[UPMIX_GEN_C] = route([0, 1], trim: -9)
            return q
        },
        UpmixTemplate(name: "Vocal reduction",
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

struct UpmixerView: View {
    @ObservedObject var vm: DSPViewModel
    /// Observed separately from `vm` so a slider drag invalidates this
    /// window and nothing else; see ToolParameters.swift.
    @ObservedObject var upmix: UpmixParameters
    /// The profile on screen. UI state only: which profile runs is the device's
    /// decision (lowest enabled profile serving the input count).
    @State private var selected = 0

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
                ScrollView {
                    HStack(alignment: .top, spacing: 0) {
                        VStack(alignment: .leading, spacing: 16) {
                            statusSection
                            Divider()
                            stageSection
                            Divider()
                            activationSection
                            Divider()
                            enginesSection
                        }
                        .toolColumn()
                        .frame(width: 400)

                        Divider()

                        VStack(alignment: .leading, spacing: 16) {
                            routingSection
                            if !centreOff {
                                Divider()
                                centreSection
                            }
                            if surroundOn {
                                Divider()
                                surroundSection
                            }
                        }
                        .toolColumn()
                    }
                    .padding(.vertical, 16)
                }
            } else {
                unsupportedNote
            }
        }
        .frame(minWidth: 900, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
                Text("Split a channel pair into front, centre, side and back channels")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            Spacer()

            if supported {
                Picker("", selection: $selected) {
                    ForEach(0..<UPMIX_NUM_PROFILES, id: \.self) { p in
                        Text(upmix.profiles[p].enabled ? "Profile \(p + 1) ●" : "Profile \(p + 1)").tag(p)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)
                .help("Two complete configurations share the engine. The lowest enabled profile that serves the active input count runs.")

                Menu {
                    ForEach(Array(UpmixTemplate.all.enumerated()), id: \.offset) { _, t in
                        Button(t.name) { vm.applyUpmixProfile(t.build(profile), profile: selected) }
                            .help(t.detail)
                    }
                } label: {
                    Text("Templates")
                        .font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!connected)
                .help("Fill this profile for a use case. Routing assumes the 8-channel output order L R C LFE Ls Rs Lb Rb.")
            }

            Toggle("", isOn: Binding(
                get: { profile.enabled },
                set: { vm.setUpmixEnabled($0, profile: selected) }
            ))
            .toggleStyle(.switch)
            .disabled(!connected || !supported)
            .help("Enable profile \(selected + 1)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.secondary)
    }

    private func note(_ s: String, warning: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 5) {
            if warning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundColor(.orange)
            }
            Text(s)
                .font(.system(size: 9))
                .foregroundColor(warning ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Status

    /// In its own hosting view: the telemetry is polled at 16 Hz while the
    /// window is open, and on the window's own tree each reading re-laid out
    /// everything. Only the pane observes it, and its height never changes.
    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("STATUS")
            // An explicit height: the host's one-off ideal-size measurement
            // comes out far too tall for this pane's flexible gauges.
            LiveGraphHost(flexibleHeight: true) {
                UpmixStatusPane(isConnected: connected, inputCount: vm.effectiveInputChannels,
                                profile: upmix.profiles, telemetry: upmix.telemetry)
            }
            .frame(height: 172)
        }
    }

    // MARK: - Stage

    private var stageSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("LAYOUT")
                Spacer()
                Text("Profile \(selected + 1)")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
            LiveGraphHost(flexibleHeight: true) {
                UpmixStagePane(profile: profile, profileIndex: selected,
                               outputNames: (0..<outputCount).map(outputName),
                               telemetry: upmix.telemetry)
            }
            .frame(height: 250)
        }
    }

    // MARK: - Activation

    private var activationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("SOURCE AND ACTIVATION")

            HStack(spacing: 10) {
                sourcePicker("Source A", value: profile.srcA) { vm.setUpmixSourceA($0, profile: selected) }
                sourcePicker("Source B", value: profile.srcB) { vm.setUpmixSourceB($0, profile: selected) }
            }

            HStack(spacing: 8) {
                Text("Runs on")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 70, alignment: .leading)
                ForEach(0..<4, id: \.self) { k in
                    let on = profile.activeCounts & (UInt8(1) << k) != 0
                    chip("\(2 * (k + 1)) ch", on: on, color: .accentColor) {
                        vm.setUpmixActiveCounts(profile.activeCounts ^ (UInt8(1) << k), profile: selected)
                    }
                    .help("Run this profile when the active input has \(2 * (k + 1)) channels")
                }
            }

            note("The profile runs when its input count matches the active input and both sources exist. A stereo-to-surround profile should run on 2 channels only, so a real 5.1 stream keeps its own centre and surrounds.")

            if profile.srcA == profile.srcB {
                note("Both sources are the same channel, so everything reads as centre.", warning: true)
            }
            if profile.activeCounts == 0 {
                note("No input count is selected, so this profile never runs.", warning: true)
            }
            if upmix.countsOverlap {
                note("Both profiles serve \(PresetSnapshot.upmixCountsText(upmix.profiles[0].activeCounts & upmix.profiles[1].activeCounts)) input; profile 1 wins there and profile 2 never runs for it.", warning: true)
            }
        }
    }

    private func sourcePicker(_ title: String, value: Int, set: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 70, alignment: .leading)
            Picker("", selection: Binding(get: { value }, set: set)) {
                ForEach(0..<inputCount, id: \.self) { i in
                    Text("\(i + 1): \(vm.inputChannelName(i))").tag(i)
                }
            }
            .labelsHidden()
            .disabled(!connected)
        }
    }

    // MARK: - Engines

    private var enginesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("ENGINES")

            HStack {
                Text("Centre")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 70, alignment: .leading)
                Picker("", selection: Binding(
                    get: { profile.centerMode },
                    set: { vm.setUpmixCenterMode($0, profile: selected) }
                )) {
                    // Off is wire value 2, but sits first here to line up with the
                    // Surround row below - the enum order is not the UI order.
                    Text("Off").tag(UPMIX_CENTER_MODE_OFF)
                    Text("Sinner").tag(UPMIX_CENTER_MODE_PASSIVE)
                    Text("Logician").tag(UPMIX_CENTER_MODE_ADAPTIVE)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(!connected)
            }

            HStack {
                Text("Surround")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 70, alignment: .leading)
                Picker("", selection: Binding(
                    get: { profile.surroundMode },
                    set: { vm.setUpmixSurroundMode($0, profile: selected) }
                )) {
                    Text("Off").tag(UPMIX_SURROUND_MODE_OFF)
                    Text("Sinner").tag(UPMIX_SURROUND_MODE_PASSIVE)
                    Text("Logician").tag(UPMIX_SURROUND_MODE_ADAPTIVE)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(!connected)
            }

            note("Logician centre gates extraction on running correlation; Logician surround uses a Pro Logic II-style matrix decoder. Sinner modes are fixed (C = 0.7071(A+B), surround = A-B), a Hafler-style passive matrix like the one in the Schiit Syn. With the centre off C is silent; with the surround off all four ambience channels are.")
        }
    }

    // MARK: - Routing

    private var routingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("ROUTING")
                Spacer()
                Button("Clear") {
                    for g in 0..<UPMIX_NUM_GEN where profile.routes[g] != UpmixRoute() {
                        vm.setUpmixRoute(g, UpmixRoute(), profile: selected)
                    }
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .disabled(!connected || profile.routedMask == 0)
            }

            // Column header: output numbers, aligned over the chips below.
            HStack(spacing: 4) {
                Spacer().frame(width: 84)
                ForEach(0..<outputCount, id: \.self) { o in
                    Text("\(o + 1)")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 24)
                        .help(outputName(o))
                }
                Spacer().frame(width: 4)
                Text("TRIM").font(.system(size: 8, weight: .bold)).foregroundColor(.secondary).frame(width: 62)
                Text("POL").font(.system(size: 8, weight: .bold)).foregroundColor(.secondary).frame(width: 28)
            }

            ForEach(0..<UPMIX_NUM_GEN, id: \.self) { g in routeRow(g) }

            note("A routed output plays the generated channel in place of the source rows the matrix sends it; every other matrix feed stays. When the upmixer is idle the output falls back to the matrix, so leave the source crosspoints in place. Several channels on one output are summed. Leave the sub on the matrix: raw A+B is the correct sub feed.")

            let disabledTargets = (0..<outputCount).filter {
                profile.routedMask & (UInt16(1) << $0) != 0 && !vm.outputEnabled[$0]
            }
            if !disabledTargets.isEmpty {
                note("Routed to disabled output\(disabledTargets.count > 1 ? "s" : "") \(disabledTargets.map { "\($0 + 1)" }.joined(separator: ", ")); it stays silent until enabled in the Matrix Mixer.", warning: true)
            }
        }
    }

    private func routeRow(_ g: Int) -> some View {
        let r = profile.routes[g]
        let silent = (g == UPMIX_GEN_C && centreOff) || (g >= UPMIX_GEN_SA && !surroundOn)
        return HStack(spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(UpmixGen.colors[g]).frame(width: 8, height: 8)
                Text(UPMIX_GEN_NAMES[g])
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(silent ? .secondary : .primary)
            }
            .frame(width: 84, alignment: .leading)
            .help(UpmixGen.help(g) + (silent ? " Silent while its engine is off." : ""))

            ForEach(0..<outputCount, id: \.self) { o in
                let on = r.outMask & (UInt16(1) << o) != 0
                Button {
                    var n = r
                    n.outMask ^= UInt16(1) << o
                    vm.setUpmixRoute(g, n, profile: selected)
                } label: {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(on ? UpmixGen.colors[g].opacity(silent ? 0.4 : 1) : Color.secondary.opacity(0.12))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(on ? 0 : 0.08)))
                        .frame(width: 24, height: 20)
                        .opacity(vm.outputEnabled[o] ? 1 : 0.45)
                }
                .buttonStyle(.plain)
                .help("\(UPMIX_GEN_NAMES[g]) to \(outputName(o))\(vm.outputEnabled[o] ? "" : " (output disabled)")")
            }

            Spacer().frame(width: 4)

            CompactGainField(gain: Binding(
                get: { r.trimDB },
                set: { db in
                    var n = r
                    n.trimQ1 = UpmixRoute.q1(fromDB: db)
                    if n != r { vm.setUpmixRoute(g, n, profile: selected) }
                }
            ))
            .opacity(r.outMask != 0 ? 1 : 0.4)
            .help("Trim in 0.5 dB steps, -40 to +6 dB")

            Button {
                var n = r
                n.invert.toggle()
                vm.setUpmixRoute(g, n, profile: selected)
            } label: {
                Text("INV")
                    .font(.system(size: 9, weight: r.invert ? .bold : .medium))
                    .foregroundColor(r.invert ? .orange : .secondary.opacity(0.5))
                    .frame(width: 28)
            }
            .buttonStyle(.plain)
            .help(r.invert ? "Polarity inverted" : "Normal polarity")
        }
        .frame(height: 24)
        .disabled(!connected)
    }

    private func chip(_ label: String, on: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .frame(width: 52, height: 24)
                .foregroundColor(on ? .white : .primary.opacity(0.6))
                .background(RoundedRectangle(cornerRadius: 6).fill(on ? color : Color.secondary.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(on ? 0 : 0.08), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!connected)
        .animation(.easeInOut(duration: 0.12), value: on)
    }

    // MARK: - Centre parameters

    private var centreSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("CENTRE")

            paramRow(title: "Strength", unit: "%", value: profile.strengthPct, range: 0...100,
                     maxDecimals: 0, scrollStep: 1, liveIndex: UPMIX_PARAM_STRENGTH,
                     help: "Centre extraction strength; scales both C and how much centre is removed from A and B. In Sinner mode this is the fixed centre gain.",
                     set: { vm.setUpmixStrength($0, profile: selected) })
            Divider()
            paramRow(title: "Centre Width", unit: "%", value: profile.centerWidthPct, range: 0...100,
                     maxDecimals: 0, scrollStep: 1, liveIndex: UPMIX_PARAM_CENTER_WIDTH,
                     help: "How much extracted centre stays in A and B. 0 = full removal (discrete centre); 100 = A and B untouched.",
                     set: { vm.setUpmixCenterWidth($0, profile: selected) })
            Divider()
            paramRow(title: "Presence", unit: "dB", value: profile.presenceDB, range: -12...12,
                     maxDecimals: 1, scrollStep: 0.5, liveIndex: UPMIX_PARAM_PRESENCE,
                     help: "Voice presence bell at 3 kHz (Q 0.6) on C. Positive brings voices forward. Stored in 0.5 dB steps.",
                     set: { vm.setUpmixPresence($0, profile: selected) })

            // The Logician steering controls do nothing in Sinner mode.
            if centreAdaptive {
                Divider()
                paramRow(title: "Correlation Threshold", unit: "%", value: profile.thresholdPct, range: 0...95,
                         maxDecimals: 0, scrollStep: 1, liveIndex: UPMIX_PARAM_THRESHOLD,
                         help: "Correlation gate. Below it nothing is extracted; above it extraction scales up to full.",
                         set: { vm.setUpmixThreshold($0, profile: selected) })
                Divider()
                paramRow(title: "Attack", unit: "ms", value: profile.attackMs, range: 1...500,
                         maxDecimals: 0, scrollStep: 1, liveIndex: UPMIX_PARAM_ATTACK,
                         help: "Centre gain rise time.",
                         set: { vm.setUpmixAttack($0, profile: selected) })
                Divider()
                paramRow(title: "Release", unit: "ms", value: profile.releaseMs, range: 5...2000,
                         maxDecimals: 0, scrollStep: 5, liveIndex: UPMIX_PARAM_RELEASE,
                         help: "Centre gain fall time.",
                         set: { vm.setUpmixRelease($0, profile: selected) })
                Divider()
                paramRow(title: "Detector HPF", unit: "Hz", value: profile.detectorHpfHz, range: 20...1000,
                         maxDecimals: 0, scrollStep: 5, liveIndex: UPMIX_PARAM_DET_HPF,
                         help: "Bass below this is ignored by the steering detector (the audio is not filtered), so bass does not pump the centre.",
                         set: { vm.setUpmixDetectorHpf($0, profile: selected) })
            }
        }
    }

    // MARK: - Surround parameters

    private var surroundSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("AMBIENCE")

            paramRow(title: "Delay", unit: "ms", value: profile.surroundDelayMs, range: 0...20,
                     maxDecimals: 1, scrollStep: 0.5, liveIndex: UPMIX_PARAM_SUR_DELAY,
                     help: "Haas delay on the side pair (precedence effect). Roughly 1 ms per foot of extra distance.",
                     set: { vm.setUpmixSurroundDelay($0, profile: selected) })
            Divider()
            paramRow(title: "Band-limit HPF", unit: "Hz", value: profile.surroundHpfHz, range: 20...2000,
                     maxDecimals: 0, scrollStep: 5, liveIndex: UPMIX_PARAM_SUR_HPF,
                     help: "Ambience high-pass, shared by sides and backs. Not an LFE crossover.",
                     set: { vm.setUpmixSurroundHpf($0, profile: selected) })
            Divider()
            paramRow(title: "Band-limit LPF", unit: "Hz", value: profile.surroundLpfHz, range: 1000...20000,
                     maxDecimals: 0, scrollStep: 100, liveIndex: UPMIX_PARAM_SUR_LPF,
                     help: "Ambience low-pass. 7 kHz is the classic surround voicing; raise for full-band ambience.",
                     set: { vm.setUpmixSurroundLpf($0, profile: selected) })
            Divider()
            paramRow(title: "Decorrelation", unit: "%", value: profile.decorrPct, range: 0...100,
                     maxDecimals: 0, scrollStep: 1, liveIndex: UPMIX_PARAM_DECORR,
                     help: "Schroeder allpass decorrelator amount. 0 disables decorrelation.",
                     set: { vm.setUpmixDecorr($0, profile: selected) })
            if backRouted {
                Divider()
                paramRow(title: "Back Offset", unit: "ms", value: profile.backOffsetMs,
                         range: UPMIX_BACK_OFFSET_MIN...UPMIX_BACK_OFFSET_MAX,
                         maxDecimals: 1, scrollStep: 0.5, liveIndex: UPMIX_PARAM_BACK_OFFSET,
                         help: "How much later the back pair arrives than the sides. The firmware caps the total back delay at about 21 ms; more distance comes from the back outputs' own delay.",
                         set: { vm.setUpmixBackOffset($0, profile: selected) })
            }
        }
    }

    // MARK: - Shared parameter row

    /// The commit closure clamps to the documented range so app state matches
    /// the firmware's silent clamping without a read-back.
    private func paramRow(title: String, unit: String, value: Float, range: ClosedRange<Float>,
                          maxDecimals: Int, scrollStep: Float, liveIndex: UInt16, help: String,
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
            isEnabled: connected,
            caption: help,
            live: { vm.sendUpmixParamToDevice(liveIndex, $0.clamped(to: range), profile: p) },
            set: { set($0.clamped(to: range)) }
        )
        // A profile switch must rebuild the rows, or a row would keep showing
        // the other profile's value until its next echo.
        .id("\(title)-\(p)")
    }
}

// MARK: - Status Pane

/// The status banner, steering gauges and generated-channel meters. Lives in
/// a `LiveGraphHost` and is the only view besides the stage that observes
/// `UpmixTelemetry`, so a reading costs the layout of this pane alone.
private struct UpmixStatusPane: View {
    let isConnected: Bool
    let inputCount: Int
    let profile: [UpmixProfile]
    @ObservedObject var telemetry: UpmixTelemetry

    private var running: UpmixProfile? {
        telemetry.activeProfile.flatMap { profile.indices.contains($0) ? profile[$0] : nil }
    }

    var body: some View {
        let p = running
        let centreOn = p.map { $0.centerMode != UPMIX_CENTER_MODE_OFF } ?? false
        let surOn = p.map { $0.surroundMode != UPMIX_SURROUND_MODE_OFF } ?? false
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 8, height: 8)
                Text(statusText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(telemetry.active ? .primary : .secondary)
                Spacer()
            }

            gauge("Correlation", (telemetry.corr + 1) / 2, String(format: "%+.2f", telemetry.corr), .accentColor)
                .opacity(telemetry.active ? 1 : 0)
            gauge("Centre gain", telemetry.centerGain, String(format: "%.0f%%", telemetry.centerGain * 100), UpmixGen.colors[UPMIX_GEN_C])
                .opacity(telemetry.active && centreOn ? 1 : 0)
            gauge("Side A gain", telemetry.lsGain, String(format: "%.0f%%", telemetry.lsGain * 100), UpmixGen.colors[UPMIX_GEN_SA])
                .opacity(telemetry.active && surOn ? 1 : 0)
            gauge("Side B gain", telemetry.rsGain, String(format: "%.0f%%", telemetry.rsGain * 100), UpmixGen.colors[UPMIX_GEN_SB])
                .opacity(telemetry.active && surOn ? 1 : 0)

            // Generated-channel peaks before trim, with a clip mark per channel.
            HStack(alignment: .bottom, spacing: 10) {
                ForEach(0..<UPMIX_NUM_GEN, id: \.self) { g in
                    VStack(spacing: 3) {
                        Circle()
                            .fill(telemetry.genClip & (1 << g) != 0 ? Color.red : Color.secondary.opacity(0.15))
                            .frame(width: 5, height: 5)
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.secondary.opacity(0.15))
                            RoundedRectangle(cornerRadius: 2)
                                .fill(UpmixGen.colors[g])
                                .frame(height: CGFloat(meterFraction(telemetry.genPeak[g])) * 34)
                                .animation(.linear(duration: 0.06), value: telemetry.genPeak[g])
                        }
                        .frame(width: 10, height: 34)
                        Text(UPMIX_GEN_SHORT[g])
                            .font(.system(size: 8, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                    .help("\(UPMIX_GEN_NAMES[g]) peak before trim; the dot lights when it passed 0 dBFS in the last second")
                }
                Spacer()
            }
            .opacity(telemetry.active ? 1 : 0.35)
        }
    }

    /// dBFS-scaled: -60 dB at the bottom, 0 dBFS at the top.
    private func meterFraction(_ peak: Float) -> Float {
        guard peak > 0 else { return 0 }
        return min(max((20 * log10(peak) + 60) / 60, 0), 1)
    }

    private var statusText: String {
        if !isConnected { return "No device connected" }
        if telemetry.active, let p = telemetry.activeProfile { return "Active - profile \(p + 1)" }
        switch telemetry.parkedReason {
        case UPMIX_PARKED_DISABLED:       return "Idle: both profiles are off"
        case UPMIX_PARKED_NO_PROFILE:     return "Idle: no profile serves \(inputCount)-channel input"
        case UPMIX_PARKED_RATE_TOO_HIGH:  return "Idle: sample rate above 48 kHz"
        case UPMIX_PARKED_NO_SOURCE:      return "Idle: a source channel is not in the input"
        case UPMIX_PARKED_FADING:         return "Fading out"
        case UPMIX_PARKED_NOTHING_ROUTED: return "Idle: nothing is routed"
        default:                          return "Idle"
        }
    }

    private var statusColor: Color {
        if !isConnected { return .secondary }
        return telemetry.active ? .green : .orange
    }

    private func gauge(_ label: String, _ value: Float, _ display: String, _ color: Color) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .frame(width: 76, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.15))
                    RoundedRectangle(cornerRadius: 3)
                        .fill(color)
                        .frame(width: max(0, min(1, CGFloat(value))) * geo.size.width)
                        .animation(.linear(duration: 0.06), value: value)
                }
            }
            .frame(height: 6)
            Text(display)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
    }
}

// MARK: - Stage Pane

/// A top-down room: the listener in the middle and a speaker for each
/// generated channel at its usual place. A routed channel is lit in its colour
/// and labelled with the outputs it lands on; one whose engine is off is drawn
/// hollow. While this profile runs, each speaker glows with its live level.
private struct UpmixStagePane: View {
    let profile: UpmixProfile
    let profileIndex: Int
    let outputNames: [String]
    @ObservedObject var telemetry: UpmixTelemetry

    private func silent(_ g: Int) -> Bool {
        (g == UPMIX_GEN_C && profile.centerMode == UPMIX_CENTER_MODE_OFF)
            || (g >= UPMIX_GEN_SA && profile.surroundMode == UPMIX_SURROUND_MODE_OFF)
    }

    private func outputsLabel(_ mask: UInt16) -> String {
        let outs = (0..<outputNames.count).filter { mask & (UInt16(1) << $0) != 0 }
        if outs.isEmpty { return "unrouted" }
        if outs.count > 2 { return "\(outs.count) outputs" }
        return outs.map { outputNames[$0] }.joined(separator: ", ")
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let centre = CGPoint(x: w / 2, y: h * 0.52)
            let rx = min(w * 0.40, 160.0), ry = h * 0.38
            let live = telemetry.active && telemetry.activeProfile == profileIndex
            ZStack {
                // Room outline and listening circle.
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(NSColor.controlBackgroundColor).opacity(0.6))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.gray.opacity(0.2)))
                Ellipse()
                    .stroke(Color.secondary.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                    .frame(width: rx * 2, height: ry * 2)
                    .position(centre)

                ListenerHead(color: .secondary)
                    .frame(width: 30, height: 34)
                    .position(centre)

                ForEach(0..<UPMIX_NUM_GEN, id: \.self) { g in
                    let a = UpmixGen.angles[g] * .pi / 180
                    let pt = CGPoint(x: centre.x + rx * CGFloat(sin(a)), y: centre.y - ry * CGFloat(cos(a)))
                    let routed = profile.routes[g].outMask != 0
                    let level = live ? CGFloat(min(1, max(0, (20 * log10(max(telemetry.genPeak[g], 1e-4)) + 50) / 50))) : 0
                    StageSpeaker(color: UpmixGen.colors[g], lit: routed && !silent(g),
                                 hollow: silent(g), glow: routed ? level : 0)
                        .frame(width: 20, height: 24)
                        .rotationEffect(.radians(a + .pi))   // cone toward the listener
                        .position(pt)
                        .help("\(UPMIX_GEN_NAMES[g]): \(outputsLabel(profile.routes[g].outMask))\(silent(g) ? " (engine off)" : "")")
                    VStack(spacing: 0) {
                        Text(UPMIX_GEN_SHORT[g])
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(routed ? UpmixGen.colors[g] : .secondary)
                        Text(outputsLabel(profile.routes[g].outMask))
                            .font(.system(size: 8))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: 90)
                    }
                    .position(x: pt.x, y: pt.y + (cos(a) < -0.3 ? -26 : 26))
                }
            }
        }
        .frame(height: 250)
    }
}

/// A loudspeaker seen from above, facing up (toward the listener once rotated).
struct StageSpeaker: View {
    let color: Color
    let lit: Bool
    var hollow = false
    var glow: CGFloat = 0

    var body: some View {
        ZStack {
            if glow > 0 {
                Circle()
                    .fill(color.opacity(0.45 * glow))
                    .frame(width: 26 + 16 * glow, height: 26 + 16 * glow)
                    .blur(radius: 6)
            }
            RoundedRectangle(cornerRadius: 3)
                .fill(lit ? color : Color.secondary.opacity(hollow ? 0 : 0.18))
                .overlay(RoundedRectangle(cornerRadius: 3)
                    .stroke(lit ? color.opacity(0.9) : Color.secondary.opacity(0.45),
                            style: StrokeStyle(lineWidth: 1, dash: hollow ? [2, 2] : [])))
            // The driver cone on the front face.
            Capsule()
                .fill(lit ? Color.white.opacity(0.75) : Color.secondary.opacity(0.35))
                .frame(width: 10, height: 3)
                .offset(y: -8)
        }
    }
}

/// A head seen from above: face toward the top, ears at the sides.
struct ListenerHead: View {
    var color: Color = .secondary
    var body: some View {
        ZStack {
            Ellipse().fill(color.opacity(0.25))
                .overlay(Ellipse().stroke(color.opacity(0.7), lineWidth: 1.2))
                .frame(width: 22, height: 26)
            // Nose.
            Path { p in
                p.move(to: CGPoint(x: -3, y: 0)); p.addLine(to: CGPoint(x: 0, y: -5)); p.addLine(to: CGPoint(x: 3, y: 0))
            }
            .stroke(color.opacity(0.7), lineWidth: 1.2)
            .offset(y: -12)
            .frame(width: 0, height: 0)
            // Ears.
            Capsule().fill(color.opacity(0.6)).frame(width: 4, height: 9).offset(x: -12.5)
            Capsule().fill(color.opacity(0.6)).frame(width: 4, height: 9).offset(x: 12.5)
        }
    }
}
