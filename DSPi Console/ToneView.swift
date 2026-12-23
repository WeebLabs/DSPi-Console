import SwiftUI

// MARK: - Tone Window Controller

class ToneWindowController: NSObject, ObservableObject {
    private var window: NSWindow?
    @Published var isVisible: Bool = false

    func show(vm: DSPViewModel) {
        if window == nil {
            let view = ToneView(vm: vm, tone: vm.tone).onboardingHint("tone")

            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 780, height: 600),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window?.title = "Tone Controls"
            let hosting = NSHostingView(rootView: view)
            // Fixed limits: the hosting view would otherwise measure the whole
            // tree on every display cycle to derive them.
            hosting.sizingOptions = []
            window?.contentView = hosting
            window?.isReleasedWhenClosed = false
            window?.delegate = self
            window?.contentMinSize = NSSize(width: 740, height: 596)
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

extension ToneWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        isVisible = false
    }
}

// MARK: - Tone View

struct ToneView: View {
    @ObservedObject var vm: DSPViewModel
    /// Observed separately from `vm` so a slider drag invalidates this
    /// window and nothing else; see ToolParameters.swift.
    @ObservedObject var tone: ToneParameters
    /// What the curve follows during a drag; see `GraphLive`.
    @State private var graphLive = GraphLive<ToneGraphKey>()

    private var controlsEnabled: Bool { vm.isDeviceConnected && vm.firmwareSupportsTone }

    /// Display name for output channel `out` (unified channel index chOut1 + out).
    private func outputName(_ out: Int) -> String {
        let idx = vm.chOut1 + out
        return idx < vm.channelNames.count ? vm.channelNames[idx] : "Out \(out + 1)"
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection

            Divider()

            if vm.firmwareSupportsTone || !vm.isDeviceConnected {
                // The curve fills the left column, so it keeps its size when
                // a mode shows fewer controls.
                HStack(alignment: .top, spacing: 0) {
                    toneGraph
                        .toolColumn()

                    Divider()

                    VStack(alignment: .leading, spacing: 14) {
                        parameterSection
                        Divider()
                        channelSection
                    }
                    .toolColumn()
                }
                .padding(.vertical, 16)
            } else {
                unsupportedNote
            }
        }
        .frame(minWidth: 620, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(systemName: "dial.medium.fill")
                .font(.system(size: 22))
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("Tone Controls")
                    .font(.system(size: 14, weight: .semibold))
                Text("Bass, treble and tilt")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { vm.toneEnabled },
                set: { vm.setTone($0) }
            ))
            .toggleStyle(.switch)
            .disabled(!controlsEnabled)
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
            Text("Requires firmware with wire format V40 or newer.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("Update the DSPi firmware to use the tone controls.")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Tone Graph

    private var toneGraph: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("TONE CURVE")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.secondary)

            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(NSColor.controlBackgroundColor).opacity(0.6))

                // In its own hosting view, so following a drag re-lays out the
                // graph alone rather than the whole window.
                LiveGraphHost(flexibleHeight: true) {
                    ToneGraphPane(
                        base: .init(mode: tone.mode, bass: tone.bassDB, treble: tone.trebleDB, tilt: tone.tiltDB),
                        isEnabled: vm.toneEnabled, live: graphLive, telemetry: vm.telemetry)
                    .padding(8)
                }
            }
            .frame(minHeight: 160, maxHeight: .infinity)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.gray.opacity(0.2), lineWidth: 1)
            )
        }
    }

    // MARK: - Parameter Section

    private var parameterSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("PARAMETERS")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)

                Text("Turning a control up cuts everything else instead of boosting, so the sound gets quieter and cannot clip. Double-click a slider to reset it.")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if vm.firmwareSupportsToneModes {
                modeRow
                Divider()
            }

            // Only the knobs the mode uses. The device keeps the others' values.
            switch tone.mode {
            case .standard:
                bassRow("The low end, below about 250 Hz.")
                Divider()
                trebleRow("The high end, above about 1.5 kHz.")
                Divider()
                tiltRow("Leans the whole range. Up is brighter, down is warmer.")
            case .quad33:
                bassRow("The level at 40 Hz. Larger settings reach further up into the midrange.")
                Divider()
                trebleRow("The level at 10 kHz. Larger settings reach further down into the midrange.")
            case .quad34:
                bassSwitch
                Divider()
                tiltRow("Leans the range around 850 Hz. Up is brighter, down is warmer.")
            }
        }
    }

    private var modeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Mode")
                .font(.system(size: 12, weight: .medium))

            Picker("Mode", selection: Binding(get: { tone.mode }, set: { vm.setToneMode($0) })) {
                ForEach(ToneMode.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .disabled(!controlsEnabled)

            Text(modeDescription)
                .font(.system(size: 9))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var modeDescription: String {
        switch tone.mode {
        case .standard: return "Steep Bass and Treble shelves that leave the midrange alone, and a straight Tilt."
        case .quad33: return "The broad Bass and Treble curves of the Quad 33 preamplifier."
        case .quad34: return "The Bass switch and Tilt control of the Quad 34 preamplifier."
        }
    }

    /// The Quad 34's Bass is a switch, so its positions are buttons rather than a slider.
    private var bassSwitch: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Bass")
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text(ToneMode.bassName(tone.bassDB))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            Picker("Bass", selection: Binding(
                get: { ToneMode.bassPosition(tone.bassDB) },
                set: { if let i = $0 { vm.setToneBass(ToneMode.bassPositions[i].value) } }
            )) {
                ForEach(ToneMode.bassPositions.indices, id: \.self) { i in
                    Text(ToneMode.bassPositions[i].short)
                        .accessibilityLabel(ToneMode.bassPositions[i].name)
                        .tag(Int?.some(i))
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .disabled(!controlsEnabled)

            HStack {
                Text("Step, Hz")
                Spacer()
                Text("Lift, dB")
            }
            .font(.system(size: 9))
            .foregroundColor(.secondary)

            Text("Step takes about 5 dB off the bass, from around the marked frequency down. Lift raises the deepest bass, which makes everything else 12 to 14 dB quieter.")
                .font(.system(size: 9))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func bassRow(_ caption: String) -> some View {
        row("Bass", tone.bassDB, tone.mode.bassRange, .bass, VC.DYN.TONE_BASS, caption: caption) { vm.setToneBass($0) }
    }

    private func trebleRow(_ caption: String) -> some View {
        row("Treble", tone.trebleDB, TONE_RANGE_DB, .treble, VC.DYN.TONE_TREBLE, caption: caption) { vm.setToneTreble($0) }
    }

    private func tiltRow(_ caption: String) -> some View {
        row("Tilt", tone.tiltDB, tone.mode.tiltRange, .tilt, VC.DYN.TONE_TILT, caption: caption) { vm.setToneTilt($0) }
    }

    private func row(_ title: String, _ value: Float, _ range: ClosedRange<Float>, _ key: ToneGraphKey, _ command: VendorCommand,
                     caption: String, set: @escaping (Float) -> Void) -> some View {
        ParameterRow(
            title: title,
            unit: "dB",
            value: value.clamped(to: range),
            range: range,
            scrollStep: 0.5,
            maxDecimals: 1,
            isEnabled: controlsEnabled,
            caption: caption,
            resetValue: 0,
            live: { v in vm.sendFloatParamToDevice(command, v); graphLive.set(key, v) },
            set: { set($0.clamped(to: range)) }
        )
    }

    // MARK: - Output Channels

    private var channelSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("OUTPUTS")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
                Spacer()
                Menu {
                    Button("All outputs") {
                        vm.setToneMask(TONE_DEFAULT_OUTPUT_MASK)
                    }
                    Button("Slot 1 only (Headphones)") {
                        vm.setToneMask(0x0003)
                    }
                    Button("None") {
                        vm.setToneMask(0x0000)
                    }
                } label: {
                    Text("Presets")
                        .font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!controlsEnabled)
            }

            Text("Keep outputs that share a crossover (woofer + tweeter, mains + sub) together so the drivers stay level with each other.")
                .font(.system(size: 9))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                ForEach(0..<vm.numOutputChannels, id: \.self) { out in
                    let on = tone.outputMask & (UInt16(1) << out) != 0
                    channelChip(out: out, on: on) {
                        vm.setToneOutputChannel(out, enabled: !on)
                    }
                }
            }
        }
    }

    private func channelChip(out: Int, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("\(out + 1)")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .frame(maxWidth: .infinity, minHeight: 26)
                .foregroundColor(on ? .white : .primary.opacity(0.6))
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(on ? Color.accentColor : Color.secondary.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.primary.opacity(on ? 0 : 0.08), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help(outputName(out))
        .disabled(!controlsEnabled)
        .animation(.easeInOut(duration: 0.12), value: on)
    }
}

// MARK: - Tone Curve

enum ToneGraphKey: Hashable { case bass, treble, tilt }

/// The tone curve, resolving live overrides over the committed values.
/// Lives in a `LiveGraphHost`, so a live update costs the layout of this view alone.
private struct ToneGraphPane: View {
    struct Base: Equatable { var mode: ToneMode; var bass, treble, tilt: Float }
    let base: Base
    let isEnabled: Bool
    @ObservedObject var live: GraphLive<ToneGraphKey>
    /// The device designs the filters for its own sample rate.
    @ObservedObject var telemetry: DeviceTelemetry

    var body: some View {
        ToneCurveView(
            response: ToneResponse(
                mode: base.mode, bassDB: live[.bass, or: base.bass], trebleDB: live[.treble, or: base.treble],
                tiltDB: live[.tilt, or: base.tilt], sampleRate: Double(telemetry.sampleRateHz)),
            isEnabled: isEnabled
        )
        .onChange(of: base) { _ in live.clear() }
    }
}

private struct ToneCurveView: View {
    let response: ToneResponse
    let isEnabled: Bool

    private static let logMin = log10(20.0)
    private static let logSpan = log10(20000.0) - logMin
    /// 0 dB sits near the top, since the curve only ever hangs from it.
    private static let ceilingDB = 3.0

    private func xPos(_ hz: Double, _ w: CGFloat) -> CGFloat {
        CGFloat((log10(hz) - Self.logMin) / Self.logSpan) * w
    }

    private func yPos(_ db: Double, _ h: CGFloat, _ floor: Double) -> CGFloat {
        CGFloat((Self.ceilingDB - db) / (Self.ceilingDB - floor)) * h
    }

    var body: some View {
        let points = (0...120).map { i -> (hz: Double, db: Double) in
            let hz = pow(10, Self.logMin + Self.logSpan * Double(i) / 120)
            return (hz, response.db(at: hz))
        }
        // The scale stays put for ordinary settings and stretches for a deep cut.
        let floor = min(-18, (points.map(\.db).min() ?? 0) - 3)

        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height

            ZStack {
                grid(w, h, floor)
                labels(w, h, floor)

                if isEnabled {
                    Path { path in
                        for (i, p) in points.enumerated() {
                            let at = CGPoint(x: xPos(p.hz, w), y: yPos(p.db, h, floor))
                            if i == 0 { path.move(to: at) } else { path.addLine(to: at) }
                        }
                    }
                    .stroke(
                        Color.accentColor,
                        style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                    )

                    Text(String(format: "Level %.1f dB", response.levelDB))
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.8))
                        .cornerRadius(4)
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                } else {
                    Text("Disabled")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary.opacity(0.5))
                        .position(x: w / 2, y: h / 2)
                }
            }
            .clipped()
        }
    }

    private func gainSteps(_ floor: Double) -> [Double] {
        Array(stride(from: 0, through: floor, by: floor < -30 ? -10 : -5))
    }

    private func grid(_ w: CGFloat, _ h: CGFloat, _ floor: Double) -> some View {
        Path { path in
            for db in gainSteps(floor) {
                let y = yPos(db, h, floor)
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: w, y: y))
            }
            for hz in [100.0, 1000, 10000] {
                let x = xPos(hz, w)
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: h))
            }
        }
        .stroke(Color.gray.opacity(0.15), lineWidth: 0.5)
    }

    private func labels(_ w: CGFloat, _ h: CGFloat, _ floor: Double) -> some View {
        ZStack {
            ForEach([100.0, 1000, 10000], id: \.self) { hz in
                Text(hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))")
                    .font(.system(size: 7, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.6))
                    .position(x: xPos(hz, w), y: h - 5)
            }
            ForEach(gainSteps(floor), id: \.self) { db in
                Text("\(Int(db))")
                    .font(.system(size: 7, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.6))
                    .position(x: 10, y: yPos(db, h, floor))
            }
        }
    }
}
