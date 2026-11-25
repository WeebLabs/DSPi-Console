import SwiftUI

// MARK: - Stereo Spatializer Window Controller

class SpatializerWindowController: NSObject, ObservableObject {
    private var window: NSWindow?
    @Published var isVisible: Bool = false

    func show(vm: DSPViewModel) {
        if window == nil {
            let view = SpatializerView(vm: vm, spatial: vm.spatial, crossfeed: vm.crossfeed, controller: self)
                .onboardingHint("spatializer")

            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window?.title = "Stereo Spatializer"
            let hosting = NSHostingView(rootView: view)
            // The controller sets the window's min and max content size itself
            // in `fit`; left to its defaults the hosting view re-measures the
            // whole tree for them on every display cycle.
            hosting.sizingOptions = []
            window?.contentView = hosting
            window?.isReleasedWhenClosed = false
            window?.delegate = self
            window?.contentMinSize = NSSize(width: 780, height: 400)
        }

        DispatchQueue.global(qos: .userInitiated).async { vm.fetchSpatialConfig() }

        window?.center()
        window?.makeKeyAndOrderFront(nil)
        isVisible = true
    }

    func hide() {
        window?.orderOut(nil)
        isVisible = false
    }

    /// Sizes the window to its content's height, keeping the top edge where it
    /// was. The modes and layouts are different heights, so the window follows
    /// whichever is showing; only its width stays free to resize.
    func fit(contentHeight: CGFloat) {
        guard let window, contentHeight > 0 else { return }
        let height = ceil(contentHeight)
        window.contentMinSize = NSSize(width: 780, height: height)
        window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: height)
        let current = window.contentRect(forFrameRect: window.frame).size
        guard abs(current.height - height) > 0.5 else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: current.width, height: height)))
        frame.origin.x = window.frame.origin.x
        frame.origin.y = window.frame.maxY - frame.height
        window.setFrame(frame, display: true, animate: window.isVisible)
    }
}

extension SpatializerWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        isVisible = false
    }
}

private struct SpatialContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Starting points

/// One click to a sensible setting for a listening situation. Each sets every
/// parameter of its mode (and leaves the other mode's alone), so applying one
/// lands on the same sound whatever came before.
private struct SpatialStartingPoint {
    let name: String
    let detail: String
    let mode: Int
    var width: Float = SPATIAL_DEFAULT_WIDTH
    var bassWidth: Float = SPATIAL_DEFAULT_BASS_WIDTH
    var shelf: Float = SPATIAL_DEFAULT_SHELF
    var span: Float = SPATIAL_DEFAULT_SPAN
    var atten: Float = SPATIAL_DEFAULT_ATTEN
    var mid: Float = SPATIAL_DEFAULT_MID

    func apply(to c: SpatialConfig) -> SpatialConfig {
        var q = c
        q.mode = mode
        if mode == SPATIAL_MODE_WIDTH {
            q.widthPct = width; q.bassWidthPct = bassWidth; q.shelfHz = shelf
        } else {
            q.spanDeg = span; q.attenDB = atten; q.midPct = mid
        }
        return q
    }

    static let width: [SpatialStartingPoint] = [
        SpatialStartingPoint(name: "Subtle", detail: "A touch wider, with Gerzon's bass lift",
                             mode: SPATIAL_MODE_WIDTH, width: 115, bassWidth: 135),
        SpatialStartingPoint(name: "Wide", detail: "The default: wider image, fuller bass spread",
                             mode: SPATIAL_MODE_WIDTH, width: 125, bassWidth: 150),
        SpatialStartingPoint(name: "Extra wide", detail: "Well past the speakers; check mono-heavy material",
                             mode: SPATIAL_MODE_WIDTH, width: 170, bassWidth: 190),
        SpatialStartingPoint(name: "Narrow", detail: "Pulls a hard-panned mix toward the middle",
                             mode: SPATIAL_MODE_WIDTH, width: 70, bassWidth: 80),
    ]

    static let xtc: [SpatialStartingPoint] = [
        SpatialStartingPoint(name: "Desktop pair", detail: "Speakers about ±10° from you, the RACE layout",
                             mode: SPATIAL_MODE_XTC, span: 10, atten: 3, mid: 100),
        SpatialStartingPoint(name: "Close pair", detail: "Laptop or soundbar drivers, about ±5°",
                             mode: SPATIAL_MODE_XTC, span: 5, atten: 3, mid: 100),
        SpatialStartingPoint(name: "Stereo triangle", detail: "A standard ±30° setup; the centre kept clean",
                             mode: SPATIAL_MODE_XTC, span: 30, atten: 4, mid: 50),
    ]
}

enum SpatialGraphKey: Hashable { case width, bassWidth, shelf, span, atten, mid }


// MARK: - Stereo Spatializer View

struct SpatializerView: View {
    @ObservedObject var vm: DSPViewModel
    /// Observed separately from `vm` so a slider drag invalidates this
    /// window and nothing else; see ToolParameters.swift.
    @ObservedObject var spatial: SpatialParameters
    /// Crossfed pairs drive headphones, so the stage is drawn with headphones
    /// for them and XTC warns.
    @ObservedObject var crossfeed: CrossfeedParameters
    @ObservedObject var controller: SpatializerWindowController

    /// What the stage follows during a drag; see `GraphLive`. Not observed here.
    @State private var graphLive = GraphLive<SpatialGraphKey>()

    private var supported: Bool { vm.firmwareSupportsSpatializer }
    private var connected: Bool { vm.isDeviceConnected }
    private var isXTC: Bool { spatial.mode == SPATIAL_MODE_XTC }
    private var pairCount: Int { vm.numOutputSlots }
    private var allPairsMask: UInt8 { UInt8((1 << pairCount) - 1) }

    /// Selected pairs that crossfeed also processes: headphone feeds.
    private var headphonePairs: UInt8 {
        vm.crossfeedEnabled ? crossfeed.outputMask & spatial.pairMask & allPairsMask : 0
    }
    /// Draw headphones when every selected pair is a headphone pair.
    private var onHeadphones: Bool {
        let sel = spatial.pairMask & allPairsMask
        return sel != 0 && headphonePairs == sel
    }

    private func outputName(_ out: Int) -> String {
        let idx = vm.chOut1 + out
        return idx < vm.channelNames.count ? vm.channelNames[idx] : "Out \(out + 1)"
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()

            if supported {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 14) {
                        stageShowcase
                        Divider()
                        pairSection
                    }
                    .toolColumn()

                    Divider()

                    VStack(alignment: .leading, spacing: 14) {
                        modeSection
                        Divider()
                        controls
                        warnings
                    }
                    .toolColumn()
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 16)
            } else {
                unsupportedNote
            }
        }
        .background(GeometryReader { geo in
            Color.clear.preference(key: SpatialContentHeightKey.self, value: geo.size.height)
        })
        .onPreferenceChange(SpatialContentHeightKey.self) { controller.fit(contentHeight: $0) }
        .frame(minWidth: 740, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.secondary)
    }

    /// Shows one of several same-slot views while keeping all of them laid
    /// out, so switching between them neither rebuilds the controls nor
    /// changes the window's height.
    private func oneOf<A: View, B: View>(_ showFirst: Bool, _ a: A, _ b: B) -> some View {
        ZStack(alignment: .topLeading) {
            a.opacity(showFirst ? 1 : 0).allowsHitTesting(showFirst).accessibilityHidden(!showFirst)
            b.opacity(showFirst ? 0 : 1).allowsHitTesting(!showFirst).accessibilityHidden(showFirst)
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.left.and.right.circle")
                .font(.system(size: 22))
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("Stereo Spatializer")
                    .font(.system(size: 14, weight: .semibold))
                Text("Widen the stereo image, or cancel speaker crosstalk")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { vm.spatialEnabled },
                set: { vm.setSpatialEnabled($0) }
            ))
            .toggleStyle(.switch)
            .disabled(!connected || !supported)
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
            Text("Requires firmware with wire format V36 or newer.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Text("Update the DSPi firmware to use the Stereo Spatializer.")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .frame(height: 240)
    }

    // MARK: - Stage

    private var stageShowcase: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionLabel(isXTC ? "SPEAKERS AND LISTENER" : (onHeadphones ? "HEADPHONE IMAGE" : "STEREO IMAGE"))
                Spacer()
                startingPointsMenu
            }
            LiveGraphHost(flexibleHeight: true) {
                SpatialStagePane(base: .init(mode: spatial.mode, width: spatial.widthPct, bassWidth: spatial.bassWidthPct,
                                             shelf: spatial.shelfHz, span: spatial.spanDeg, atten: spatial.attenDB,
                                             mid: spatial.midPct),
                                 enabled: vm.spatialEnabled, headphones: onHeadphones, live: graphLive)
            }
            .frame(height: SpatialStage.height)
            ZStack(alignment: .topLeading) {
                caption(Self.xtcCaption, shown: isXTC)
                caption(Self.headphoneCaption, shown: !isXTC && onHeadphones)
                caption(Self.speakerCaption, shown: !isXTC && !onHeadphones)
            }
        }
    }

    private func caption(_ s: String, shown: Bool) -> some View {
        Text(s)
            .font(.system(size: 10))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .opacity(shown ? 1 : 0)
            .accessibilityHidden(!shown)
    }

    private static let xtcCaption = "Each speaker also sends an inverted, delayed copy of the other side that cancels its leak to the far ear, so the image reaches beyond the speakers. Sit centred: the sweet spot is narrow."
    private static let headphoneCaption = "Width scales the difference between the channels; the centre stays where it is. These pairs are also crossfed for headphones."
    private static let speakerCaption = "Width scales the difference between the channels; anything in the centre stays put, so the mono sum is unchanged."

    private var startingPointsMenu: some View {
        Menu {
            Section("Width") {
                ForEach(Array(SpatialStartingPoint.width.enumerated()), id: \.offset) { _, p in
                    Button("\(p.name) - \(p.detail)") { applyStartingPoint(p) }
                }
            }
            Section("Crosstalk cancellation (speakers)") {
                ForEach(Array(SpatialStartingPoint.xtc.enumerated()), id: \.offset) { _, p in
                    Button("\(p.name) - \(p.detail)") { applyStartingPoint(p) }
                }
            }
        } label: {
            Text("Starting Points")
                .font(.system(size: 11))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!connected)
    }

    private func applyStartingPoint(_ p: SpatialStartingPoint) {
        vm.applySpatialConfig(p.apply(to: spatial.config(enabled: vm.spatialEnabled)))
    }

    // MARK: - Mode

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("MODE")
            HStack(spacing: 10) {
                modeCard(SPATIAL_MODE_WIDTH, title: "Width",
                         detail: onHeadphones ? "Headphones or speakers" : "Speakers or headphones",
                         icon: AnyView(WidthModeIcon()))
                modeCard(SPATIAL_MODE_XTC, title: "Crosstalk Cancellation",
                         detail: "Speakers only",
                         icon: AnyView(XTCModeIcon()))
            }
        }
    }

    private func modeCard(_ mode: Int, title: String, detail: String, icon: AnyView) -> some View {
        let on = spatial.mode == mode
        return Button(action: { if !on { vm.setSpatialMode(mode) } }) {
            HStack(spacing: 10) {
                icon
                    .frame(width: 34, height: 28)
                    .foregroundColor(on ? .white : .accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(on ? .white : .primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(detail)
                        .font(.system(size: 9))
                        .foregroundColor(on ? .white.opacity(0.85) : .secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color.accentColor : Color.secondary.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(on ? 0 : 0.08), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!connected)
        .animation(.easeInOut(duration: 0.15), value: on)
    }

    // MARK: - Controls

    /// Both modes' rows stay laid out (see `oneOf`); trim and the boost line
    /// apply to either.
    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            oneOf(!isXTC, widthControls, xtcControls)
            Divider()
            paramRow("Trim", "dB", spatial.trimDB, SPATIAL_TRIM_RANGE, step: 0.5, decimals: 1, key: nil,
                     command: VC.FX.SPATIAL_TRIM,
                     help: "Output level of the stage, in both modes. Lower it to keep headroom for the boost below.",
                     set: vm.setSpatialTrim)
            levelCostLine
        }
    }

    private var widthControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionLabel("WIDTH")
            paramRow("Width", "%", spatial.widthPct, SPATIAL_WIDTH_RANGE, step: 1, decimals: 0, key: .width,
                     command: VC.FX.SPATIAL_WIDTH, ends: ("Mono", "Double"),
                     help: "Side gain above the shelf corner. 100 % leaves the image as it is; 0 % is mono.",
                     set: vm.setSpatialWidth)
            Divider()
            paramRow("Bass Width", "%", spatial.bassWidthPct, SPATIAL_WIDTH_RANGE, step: 1, decimals: 0, key: .bassWidth,
                     command: VC.FX.SPATIAL_BASS_WIDTH,
                     help: "Side gain below the shelf corner. Gerzon's shuffler widens the bass most, where the ears hear width least.",
                     set: vm.setSpatialBassWidth)
            Divider()
            paramRow("Shelf Corner", "Hz", spatial.shelfHz, SPATIAL_SHELF_RANGE, step: 10, decimals: 0, key: .shelf,
                     command: VC.FX.SPATIAL_SHELF,
                     help: "Where the side gain changes from Bass Width to Width. Gerzon's shuffler corner is near 700 Hz.",
                     set: vm.setSpatialShelf)
        }
    }

    private var xtcControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionLabel("CROSSTALK CANCELLATION")
            paramRow("Speaker Angle", "°", spatial.spanDeg, SPATIAL_SPAN_RANGE, step: 0.5, decimals: 1, key: .span,
                     command: VC.FX.SPATIAL_SPAN, ends: ("Close", "Wide"),
                     help: "Each speaker's angle from straight ahead, seen from your seat. It sets the cancellation delay, so measure it: ±10° suits a desktop pair, a standard stereo triangle is ±30°.",
                     set: vm.setSpatialSpan)
            Divider()
            paramRow("Attenuation", "dB", spatial.attenDB, SPATIAL_ATTEN_RANGE, step: 0.5, decimals: 1, key: .atten,
                     command: VC.FX.SPATIAL_ATTEN,
                     help: "How much quieter each cancelling pass is. Less attenuation cancels deeper and widens more, but costs headroom (up to +12 dB at 2.5 dB).",
                     set: vm.setSpatialAtten)
            Divider()
            paramRow("Mid Amount", "%", spatial.midPct, SPATIAL_MID_RANGE, step: 1, decimals: 0, key: .mid,
                     command: VC.FX.SPATIAL_MID,
                     help: "100 % is the full canceller: each ear gets exactly its own channel. Lower values leave the centre untouched and cancel only the side signal, trading cancellation for less colouration of voices.",
                     set: vm.setSpatialMid)
        }
    }

    /// Worst-case steady-state boost of the stage (spec §5), trim included.
    private var worstBoostDB: Float {
        let boost: Float
        if isXTC {
            let g = powf(10, -spatial.attenDB / 20)
            boost = 20 * log10f(1 / (1 - min(g, 0.75)))
        } else {
            boost = 20 * log10f(max(1, max(spatial.widthPct, spatial.bassWidthPct) / 100))
        }
        return boost + spatial.trimDB
    }

    private var levelCostLine: some View {
        let b = worstBoostDB
        return HStack(spacing: 6) {
            Image(systemName: b > 3 ? "exclamationmark.triangle.fill" : "speaker.wave.2")
                .font(.system(size: 10))
                .foregroundColor(b > 3 ? .orange : .secondary)
            Text(b > 0.05 ? String(format: "Can boost by up to %+.1f dB", b) : "No boost above the input level")
                .font(.system(size: 10, weight: .medium))
            Spacer()
        }
        .help(isXTC
              ? "The canceller is a resonant loop: some frequencies come out louder than they went in. Lower the trim or use the output limiter on these outputs."
              : "Content that differs between the channels (anti-phase in the extreme) is raised by the larger width. Lower the trim or use the output limiter.")
    }

    // MARK: - Output pairs

    private var pairSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionLabel("OUTPUT PAIRS")
                Spacer()
                Menu {
                    Button("All pairs") { vm.setSpatialPairMask(allPairsMask) }
                    Button("Pair 1 only") { vm.setSpatialPairMask(0x01) }
                    Button("None") { vm.setSpatialPairMask(0x00) }
                } label: {
                    Text("Presets").font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!connected)
            }

            HStack(spacing: 6) {
                ForEach(0..<pairCount, id: \.self) { p in pairChip(p) }
            }

            Text("Runs on the stereo pairs selected, after the matrix and before crossfeed. The mono sub is never processed.")
                .font(.system(size: 9))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pairChip(_ p: Int) -> some View {
        let on = spatial.pairMask & (UInt8(1) << p) != 0
        let phones = vm.crossfeedEnabled && crossfeed.outputMask & (UInt8(1) << p) != 0
        return Button(action: { vm.setSpatialPair(p, enabled: !on) }) {
            HStack(spacing: 4) {
                Text("\(p + 1)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                Image(systemName: phones ? "headphones" : "hifispeaker.2")
                    .font(.system(size: 9))
                    .opacity(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 26)
            .foregroundColor(on ? .white : .primary.opacity(0.6))
            .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color.accentColor : Color.secondary.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(on ? 0 : 0.08), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("\(outputName(2 * p)) / \(outputName(2 * p + 1))\(phones ? " (crossfed: headphones)" : "")")
        .disabled(!connected)
        .animation(.easeInOut(duration: 0.12), value: on)
    }

    // MARK: - Warnings

    @ViewBuilder
    private var warnings: some View {
        let sel = spatial.pairMask & allPairsMask
        VStack(alignment: .leading, spacing: 6) {
            if vm.spatialEnabled && sel == 0 {
                warning("No output pair is selected, so nothing is processed.")
            }
            if isXTC && headphonePairs != 0 {
                warning("Crossfeed also runs on pair \(pairList(headphonePairs)). Crosstalk cancellation is for loudspeakers and crossfeed for headphones; on headphones use Width.")
            } else if headphonePairs != 0 && vm.spatialEnabled {
                warning("Crossfeed also runs on pair \(pairList(headphonePairs)). They work together, but crossfeed narrows what Width widens.", caution: false)
            }
            if isXTC, let unlinked = unlinkedLimiterPairs, unlinked != 0 {
                warning("The output limiter on pair \(pairList(unlinked)) is not linked. Unlinked limiting breaks the cancellation; put both outputs in one link group.")
            }
        }
    }

    /// Selected pairs whose outputs both have a limiter, in different (or no)
    /// link groups.
    private var unlinkedLimiterPairs: UInt8? {
        let outs = vm.limiter.outputs
        var m: UInt8 = 0
        for p in 0..<pairCount where spatial.pairMask & (UInt8(1) << p) != 0 {
            let a = 2 * p, b = 2 * p + 1
            guard b < outs.count else { continue }
            let la = outs[a], lb = outs[b]
            if (la.enabled || lb.enabled) && (la.linkGroup == 0 || la.linkGroup != lb.linkGroup) {
                m |= UInt8(1) << p
            }
        }
        return m
    }

    private func pairList(_ m: UInt8) -> String {
        (0..<pairCount).filter { m & (UInt8(1) << $0) != 0 }.map { "\($0 + 1)" }.joined(separator: ", ")
    }

    private func warning(_ s: String, caution: Bool = true) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: caution ? "exclamationmark.triangle.fill" : "info.circle")
                .font(.system(size: 9))
                .foregroundColor(caution ? .orange : .secondary)
            Text(s)
                .font(.system(size: 9))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Shared parameter row

    private func paramRow(_ title: String, _ unit: String, _ value: Float, _ range: ClosedRange<Float>,
                          step: Float, decimals: Int, key: SpatialGraphKey?, command: VendorCommand,
                          ends: (String, String)? = nil, help: String,
                          set: @escaping (Float) -> Void) -> some View {
        ParameterRow(
            title: title,
            unit: unit,
            value: value,
            range: range,
            scrollStep: step,
            maxDecimals: decimals,
            ends: ends,
            isEnabled: connected,
            caption: help,
            live: { v in
                let c = v.clamped(to: range)
                vm.sendFloatParamToDevice(command, c)
                if let key { graphLive.set(key, c) }
            },
            set: { set($0.clamped(to: range)) }
        )
    }
}

// MARK: - Mode icons

/// Two speakers with arrows pushing outward.
private struct WidthModeIcon: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            for x in [w * 0.30, w * 0.70] {
                ctx.fill(Path(roundedRect: CGRect(x: x - 4, y: h * 0.30, width: 8, height: 11), cornerRadius: 1.5),
                         with: .foreground)
            }
            var arrows = Path()
            arrows.move(to: CGPoint(x: w * 0.16, y: h * 0.75)); arrows.addLine(to: CGPoint(x: w * 0.02, y: h * 0.75))
            arrows.move(to: CGPoint(x: w * 0.08, y: h * 0.62)); arrows.addLine(to: CGPoint(x: w * 0.02, y: h * 0.75))
            arrows.addLine(to: CGPoint(x: w * 0.08, y: h * 0.88))
            arrows.move(to: CGPoint(x: w * 0.84, y: h * 0.75)); arrows.addLine(to: CGPoint(x: w * 0.98, y: h * 0.75))
            arrows.move(to: CGPoint(x: w * 0.92, y: h * 0.62)); arrows.addLine(to: CGPoint(x: w * 0.98, y: h * 0.75))
            arrows.addLine(to: CGPoint(x: w * 0.92, y: h * 0.88))
            ctx.stroke(arrows, with: .foreground, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
    }
}

/// Two speakers, a head, and a crossed-out crosstalk path.
private struct XTCModeIcon: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let l = CGPoint(x: w * 0.25, y: h * 0.22), r = CGPoint(x: w * 0.75, y: h * 0.22)
            for p in [l, r] {
                ctx.fill(Path(roundedRect: CGRect(x: p.x - 4, y: p.y - 5, width: 8, height: 10), cornerRadius: 1.5),
                         with: .foreground)
            }
            ctx.stroke(Path(ellipseIn: CGRect(x: w * 0.5 - 5, y: h * 0.68, width: 10, height: 10)),
                       with: .foreground, lineWidth: 1.3)
            var cross = Path()
            cross.move(to: CGPoint(x: l.x, y: l.y + 6)); cross.addLine(to: CGPoint(x: w * 0.5 + 5, y: h * 0.72))
            ctx.stroke(cross, with: .foreground, style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            var x = Path()
            let m = CGPoint(x: (l.x + w * 0.5 + 5) / 2, y: (l.y + 6 + h * 0.72) / 2)
            x.move(to: CGPoint(x: m.x - 3, y: m.y - 3)); x.addLine(to: CGPoint(x: m.x + 3, y: m.y + 3))
            x.move(to: CGPoint(x: m.x + 3, y: m.y - 3)); x.addLine(to: CGPoint(x: m.x - 3, y: m.y + 3))
            ctx.stroke(x, with: .foreground, lineWidth: 1.5)
        }
    }
}

// MARK: - Stage Pane

/// The stage, resolving live drag overrides over the committed values. Lives
/// in a `LiveGraphHost`, so following a drag lays out this pane alone.
private struct SpatialStagePane: View {
    struct Base: Equatable {
        var mode: Int
        var width, bassWidth, shelf, span, atten, mid: Float
    }
    let base: Base
    let enabled: Bool
    let headphones: Bool
    @ObservedObject var live: GraphLive<SpatialGraphKey>

    var body: some View {
        SpatialStage(mode: base.mode,
                     width: live[.width, or: base.width],
                     bassWidth: live[.bassWidth, or: base.bassWidth],
                     shelf: live[.shelf, or: base.shelf],
                     span: live[.span, or: base.span],
                     atten: live[.atten, or: base.atten],
                     mid: live[.mid, or: base.mid],
                     enabled: enabled, headphones: headphones)
            .frame(height: SpatialStage.height)
            .onChange(of: base) { _ in live.clear() }
    }
}

// MARK: - Stage drawing

enum StageInk {
    static let image = Color(red: 0.32, green: 0.62, blue: 1.00)
    static let bass = Color(red: 1.00, green: 0.64, blue: 0.26)
    static let cancel = Color(red: 0.97, green: 0.36, blue: 0.42)
    static let virtual = Color(red: 0.66, green: 0.50, blue: 1.00)
}

/// Polar layout shared by both modes (and the upmixer room): the listener near the bottom, angles
/// measured from straight ahead, positive to the right.
struct StageGeometry {
    let size: CGSize
    /// Listener height as a fraction of the pane: low for a front stage,
    /// centred for a surround room.
    var headY: CGFloat = 0.80
    var head: CGPoint { CGPoint(x: size.width / 2, y: size.height * headY) }
    var radius: CGFloat { min(size.width * 0.42, size.height * 0.64) }

    func point(_ deg: Double, _ r: CGFloat) -> CGPoint {
        let a = deg * .pi / 180
        return CGPoint(x: head.x + r * CGFloat(sin(a)), y: head.y - r * CGFloat(cos(a)))
    }
    func arc(_ half: Double, _ r: CGFloat) -> Path {
        Path { p in
            p.addArc(center: head, radius: r, startAngle: .degrees(-90 - half), endAngle: .degrees(-90 + half), clockwise: false)
        }
    }
    func wedge(_ half: Double, _ r0: CGFloat, _ r1: CGFloat) -> Path {
        Path { p in
            p.addArc(center: head, radius: r1, startAngle: .degrees(-90 - half), endAngle: .degrees(-90 + half), clockwise: false)
            p.addArc(center: head, radius: r0, startAngle: .degrees(-90 + half), endAngle: .degrees(-90 - half), clockwise: true)
            p.closeSubpath()
        }
    }
    var leftEar: CGPoint { CGPoint(x: head.x - 14, y: head.y + 1) }
    var rightEar: CGPoint { CGPoint(x: head.x + 14, y: head.y + 1) }
}

enum StagePainter {
    /// Range rings and angle spokes, like a polar plot seen from above.
    static func grid(_ ctx: GraphicsContext, _ g: StageGeometry) {
        let R = g.radius
        for f in [0.34, 0.67, 1.0] as [CGFloat] {
            ctx.stroke(g.arc(90, R * f), with: .color(.primary.opacity(f == 1 ? 0.10 : 0.06)), lineWidth: 1)
        }
        var spokes = Path()
        for d in stride(from: -90.0, through: 90.0, by: 15) {
            spokes.move(to: g.point(d, R * 0.16)); spokes.addLine(to: g.point(d, R))
        }
        ctx.stroke(spokes, with: .color(.primary.opacity(0.045)), lineWidth: 1)
        for d in [-90.0, -60.0, 60.0, 90.0] {
            ctx.draw(Text("\(Int(abs(d)))°").font(.system(size: 8, weight: .medium)).foregroundColor(.secondary.opacity(0.7)),
                     at: g.point(d, R + 10))
        }
    }

    /// A cabinet seen from above, its baffle and waves facing the listener.
    static func speaker(_ ctx: GraphicsContext, _ g: StageGeometry, at deg: Double, r: CGFloat,
                        tint: Color, ghost: Bool = false, waves: Int = 3) {
        var c = ctx
        let p = g.point(deg, r)
        c.translateBy(x: p.x, y: p.y)
        c.rotate(by: .degrees(deg))      // local +y now points at the listener
        let box = Path(roundedRect: CGRect(x: -11, y: -13, width: 22, height: 26), cornerRadius: 5)
        if ghost {
            c.fill(box, with: .color(tint.opacity(0.10)))
            c.stroke(box, with: .color(tint.opacity(0.85)), style: StrokeStyle(lineWidth: 1.2, dash: [3, 2.5]))
        } else {
            c.drawLayer { l in
                l.addFilter(.shadow(color: .black.opacity(0.35), radius: 4, y: 2))
                l.fill(box, with: .linearGradient(Gradient(colors: [Color(white: 0.46), Color(white: 0.20)]),
                                                  startPoint: CGPoint(x: -11, y: -13), endPoint: CGPoint(x: 11, y: 13)))
            }
            c.stroke(box, with: .color(.white.opacity(0.18)), lineWidth: 0.8)
            c.fill(Path(roundedRect: CGRect(x: -11, y: 8.5, width: 22, height: 4.5), cornerRadius: 2.2), with: .color(tint))
        }
        for i in 0..<waves {
            let wr = 9 + CGFloat(i) * 6.5
            let wave = Path { q in
                q.addArc(center: CGPoint(x: 0, y: 13), radius: wr, startAngle: .degrees(58), endAngle: .degrees(122), clockwise: false)
            }
            c.stroke(wave, with: .color(tint.opacity((ghost ? 0.4 : 0.7) - 0.18 * Double(i))),
                     style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
        }
    }

    /// The listener from above: a soft halo, ears, and a nose pointing ahead.
    static func listener(_ ctx: GraphicsContext, _ g: StageGeometry, tint: Color, headphones: Bool) {
        let h = g.head
        ctx.fill(Path(ellipseIn: CGRect(x: h.x - 46, y: h.y - 46, width: 92, height: 92)),
                 with: .radialGradient(Gradient(colors: [tint.opacity(0.22), tint.opacity(0)]),
                                       center: h, startRadius: 0, endRadius: 46))
        let skin = GraphicsContext.Shading.linearGradient(
            Gradient(colors: [Color.primary.opacity(0.80), Color.primary.opacity(0.55)]),
            startPoint: CGPoint(x: h.x, y: h.y - 16), endPoint: CGPoint(x: h.x, y: h.y + 16))
        for e in [g.leftEar, g.rightEar] {
            ctx.fill(Path(ellipseIn: CGRect(x: e.x - 3.5, y: e.y - 5.5, width: 7, height: 11)), with: skin)
        }
        ctx.drawLayer { l in
            l.addFilter(.shadow(color: .black.opacity(0.3), radius: 3, y: 1.5))
            l.fill(Path(ellipseIn: CGRect(x: h.x - 13, y: h.y - 15, width: 26, height: 30)), with: skin)
        }
        let nose = Path { p in
            p.move(to: CGPoint(x: h.x - 4, y: h.y - 13)); p.addLine(to: CGPoint(x: h.x, y: h.y - 20))
            p.addLine(to: CGPoint(x: h.x + 4, y: h.y - 13)); p.closeSubpath()
        }
        ctx.fill(nose, with: .color(.primary.opacity(0.75)))

        guard headphones else { return }
        let band = Path { p in
            p.move(to: CGPoint(x: h.x - 15, y: h.y))
            p.addQuadCurve(to: CGPoint(x: h.x + 15, y: h.y), control: CGPoint(x: h.x, y: h.y + 3))
        }
        ctx.stroke(band, with: .color(tint), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
        for s in [-1.0, 1.0] as [CGFloat] {
            let cup = Path(roundedRect: CGRect(x: h.x + s * 17 - 5, y: h.y - 9, width: 10, height: 19), cornerRadius: 4.5)
            ctx.drawLayer { l in
                l.addFilter(.shadow(color: tint.opacity(0.6), radius: 5))
                l.fill(cup, with: .linearGradient(Gradient(colors: [tint, tint.opacity(0.7)]),
                                                 startPoint: CGPoint(x: h.x, y: h.y - 9), endPoint: CGPoint(x: h.x, y: h.y + 10)))
            }
            ctx.stroke(cup, with: .color(.white.opacity(0.35)), lineWidth: 0.8)
        }
    }

    /// A glowing band of sound: a radial fill and a bright edge with end caps.
    static func field(_ ctx: GraphicsContext, _ g: StageGeometry, half: Double, r0: CGFloat, r1: CGFloat,
                      tint: Color, edge: CGFloat) {
        let h = max(half, 0.8)
        ctx.fill(g.wedge(h, r0, r1),
                 with: .radialGradient(Gradient(colors: [tint.opacity(0.0), tint.opacity(0.12), tint.opacity(0.34)]),
                                       center: g.head, startRadius: r0, endRadius: r1))
        ctx.drawLayer { l in
            l.addFilter(.blur(radius: 4))
            l.stroke(g.arc(h, r1), with: .color(tint.opacity(0.7)), style: StrokeStyle(lineWidth: edge + 4, lineCap: .round))
        }
        ctx.stroke(g.arc(h, r1), with: .color(tint), style: StrokeStyle(lineWidth: edge, lineCap: .round))
        for d in [-h, h] {
            let p = g.point(d, r1)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - edge, y: p.y - edge, width: edge * 2, height: edge * 2)), with: .color(.white))
            ctx.stroke(Path(ellipseIn: CGRect(x: p.x - edge, y: p.y - edge, width: edge * 2, height: edge * 2)),
                       with: .color(tint), lineWidth: 1.5)
        }
    }

    static func tick(_ ctx: GraphicsContext, _ g: StageGeometry, at deg: Double, r: CGFloat) {
        var p = Path()
        p.move(to: g.point(deg, r - 6)); p.addLine(to: g.point(deg, r + 6))
        ctx.stroke(p, with: .color(.primary.opacity(0.35)), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
    }
}

/// A top-down picture of what the stage does.
///
/// Width: the listener between two speakers at ±30° (or wearing headphones);
/// the image is a glowing band whose spread follows Width, with Bass Width as
/// a warm inner band, and ticks marking the unprocessed ±30°. Crosstalk
/// cancellation: the speakers at the set angle, direct paths to the near ears,
/// crosstalk to the far ears struck out, and ghost speakers where the
/// widened image now appears. Both modes stay drawn and crossfade, so
/// switching modes never rebuilds the pane.
struct SpatialStage: View {
    static let height: CGFloat = 280

    let mode: Int
    let width: Float
    let bassWidth: Float
    let shelf: Float
    let span: Float
    let atten: Float
    let mid: Float
    let enabled: Bool
    let headphones: Bool

    private var isXTC: Bool { mode == SPATIAL_MODE_XTC }
    /// Cancellation depth, 0 (none) to 1 (deepest the firmware allows).
    private var reach: Double { Double(min(powf(10, -atten / 20), 0.75) / 0.75) }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(LinearGradient(colors: [Color(NSColor.controlBackgroundColor),
                                              Color(NSColor.windowBackgroundColor).opacity(0.5)],
                                     startPoint: .top, endPoint: .bottom))

            ZStack {
                Canvas { ctx, size in StagePainter.grid(ctx, StageGeometry(size: size)) }
                Canvas { ctx, size in drawWidth(ctx, StageGeometry(size: size)) }
                    .opacity(isXTC ? 0 : 1)
                Canvas { ctx, size in drawXTC(ctx, StageGeometry(size: size)) }
                    .opacity(isXTC ? 1 : 0)
            }
            .opacity(enabled ? 1 : 0.45)
            .saturation(enabled ? 1 : 0.1)

            legend
                .padding(10)

            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .animation(.easeInOut(duration: 0.25), value: mode)
        .animation(.easeInOut(duration: 0.25), value: enabled)
    }

    // MARK: Legend

    private var legend: some View {
        ZStack {
            legendRow(left: [chip(StageInk.image, String(format: "Width %.0f%%", width)),
                             chip(StageInk.bass, String(format: "Bass %.0f%%", bassWidth))],
                      right: chip(nil, String(format: "Shelf %.0f Hz", shelf)))
                .opacity(isXTC ? 0 : 1)
            legendRow(left: [chip(StageInk.image, String(format: "Speakers ±%.1f°", span)),
                             chip(StageInk.cancel, String(format: "Cancel %.1f dB", atten))],
                      right: chip(StageInk.virtual, String(format: "Mid %.0f%%", mid)))
                .opacity(isXTC ? 1 : 0)
            if !enabled {
                VStack {
                    Spacer()
                    HStack { Spacer(); chip(nil, "Bypassed") }
                }
            }
        }
    }

    private func legendRow(left: [AnyView], right: AnyView) -> some View {
        VStack {
            HStack(spacing: 6) {
                ForEach(left.indices, id: \.self) { left[$0] }
                Spacer()
                right
            }
            Spacer()
        }
    }

    private func chip(_ dot: Color?, _ text: String) -> AnyView {
        AnyView(HStack(spacing: 5) {
            if let dot {
                Circle().fill(dot).frame(width: 6, height: 6)
                    .shadow(color: dot.opacity(0.8), radius: 2)
            }
            Text(text)
                .font(.system(size: 9.5, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(.primary.opacity(0.85))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color(NSColor.windowBackgroundColor).opacity(0.85)))
        .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 1)))
    }

    // MARK: Width

    private func drawWidth(_ ctx: GraphicsContext, _ g: StageGeometry) {
        let R = g.radius
        // ±30° at 100 %, capped for the drawing at ±84°.
        let imageHalf = min(84, 30 * Double(width) / 100)
        let bassHalf = min(84, 30 * Double(bassWidth) / 100)
        let imageR = R * 0.74, bassR = R * 0.50

        StagePainter.field(ctx, g, half: bassHalf, r0: R * 0.24, r1: bassR, tint: StageInk.bass, edge: 2.5)
        StagePainter.field(ctx, g, half: imageHalf, r0: R * 0.30, r1: imageR, tint: StageInk.image, edge: 3)

        // The unprocessed image, for reference.
        for d in [-30.0, 30.0] {
            StagePainter.tick(ctx, g, at: d, r: imageR)
            StagePainter.tick(ctx, g, at: d, r: bassR)
        }
        for (d, s) in [(-imageHalf, "L"), (imageHalf, "R")] {
            ctx.draw(Text(s).font(.system(size: 9, weight: .bold)).foregroundColor(StageInk.image),
                     at: g.point(d, imageR + 13))
        }

        if !headphones {
            for d in [-30.0, 30.0] {
                StagePainter.speaker(ctx, g, at: d, r: R * 0.95, tint: StageInk.image)
            }
        }
        StagePainter.listener(ctx, g, tint: StageInk.image, headphones: headphones)
    }

    // MARK: Crosstalk cancellation

    private func drawXTC(_ ctx: GraphicsContext, _ g: StageGeometry) {
        let R = g.radius
        let speakerR = R * 0.95
        // Drawn at 1.6x the true angle so a ±5° pair is still two speakers;
        // the legend carries the real value.
        let drawn = min(50, Double(span) * 1.6)
        // Where the widened image appears: a sketch of the cancellation
        // depth, not a model of it.
        let virtualHalf = drawn + (74 - drawn) * reach
        let spL = g.point(-drawn, speakerR), spR = g.point(drawn, speakerR)

        // Sweet spot: narrows as the cancellation deepens.
        let sw = 86 - 30 * CGFloat(reach)
        let sweet = Path(ellipseIn: CGRect(x: g.head.x - sw / 2, y: g.head.y - 26, width: sw, height: 52))
        ctx.fill(sweet, with: .radialGradient(Gradient(colors: [StageInk.virtual.opacity(0.16), StageInk.virtual.opacity(0.02)]),
                                              center: g.head, startRadius: 0, endRadius: sw / 2))
        ctx.stroke(sweet, with: .color(StageInk.virtual.opacity(0.45)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        ctx.draw(Text("SWEET SPOT").font(.system(size: 7.5, weight: .bold)).foregroundColor(StageInk.virtual.opacity(0.9)),
                 at: CGPoint(x: g.head.x, y: g.head.y + 34))

        // The widened image and the ghost speakers it implies.
        StagePainter.field(ctx, g, half: virtualHalf, r0: R * 0.36, r1: R * 0.72, tint: StageInk.virtual, edge: 3)
        if mid < 100 {
            // Centre left alone by Mid: a mark at the front of the image.
            let c = g.point(0, R * 0.72)
            let d = Path { p in
                p.move(to: CGPoint(x: c.x, y: c.y - 5)); p.addLine(to: CGPoint(x: c.x + 5, y: c.y))
                p.addLine(to: CGPoint(x: c.x, y: c.y + 5)); p.addLine(to: CGPoint(x: c.x - 5, y: c.y)); p.closeSubpath()
            }
            ctx.fill(d, with: .color(StageInk.image))
            ctx.stroke(d, with: .color(.white.opacity(0.8)), lineWidth: 1)
        }
        if virtualHalf - drawn > 6 {
            for s in [-1.0, 1.0] {
                let moved = Path { p in
                    p.addArc(center: g.head, radius: speakerR,
                             startAngle: .degrees(-90 + s * (drawn + 7)), endAngle: .degrees(-90 + s * (virtualHalf - 7)),
                             clockwise: s < 0)
                }
                ctx.stroke(moved, with: .color(StageInk.virtual.opacity(0.55)), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [2, 3]))
                StagePainter.speaker(ctx, g, at: s * virtualHalf, r: speakerR, tint: StageInk.virtual, ghost: true, waves: 2)
            }
        }

        // Crosstalk to the far ears, struck out in proportion to the depth.
        for (a, b) in [(spL, g.rightEar), (spR, g.leftEar)] {
            let path = Path { p in p.move(to: a); p.addLine(to: b) }
            ctx.stroke(path, with: .color(StageInk.cancel.opacity(0.30 + 0.45 * reach)),
                       style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [3, 3]))
            let m = CGPoint(x: a.x + (b.x - a.x) * 0.56, y: a.y + (b.y - a.y) * 0.56)
            let badge = Path(ellipseIn: CGRect(x: m.x - 7, y: m.y - 7, width: 14, height: 14))
            ctx.drawLayer { l in
                l.opacity = 0.45 + 0.55 * reach
                l.addFilter(.shadow(color: StageInk.cancel.opacity(0.7), radius: 4))
                l.fill(badge, with: .color(StageInk.cancel))
            }
            var x = Path()
            x.move(to: CGPoint(x: m.x - 3, y: m.y - 3)); x.addLine(to: CGPoint(x: m.x + 3, y: m.y + 3))
            x.move(to: CGPoint(x: m.x + 3, y: m.y - 3)); x.addLine(to: CGPoint(x: m.x - 3, y: m.y + 3))
            ctx.stroke(x, with: .color(.white), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        }

        // Direct paths to the near ears.
        for (a, b) in [(spL, g.leftEar), (spR, g.rightEar)] {
            let path = Path { p in p.move(to: a); p.addLine(to: b) }
            ctx.stroke(path, with: .linearGradient(Gradient(colors: [StageInk.image, StageInk.image.opacity(0.35)]),
                                                   startPoint: a, endPoint: b),
                       style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
        }

        for d in [-drawn, drawn] {
            StagePainter.speaker(ctx, g, at: d, r: speakerR, tint: StageInk.image)
        }
        StagePainter.listener(ctx, g, tint: StageInk.image, headphones: false)
    }
}
