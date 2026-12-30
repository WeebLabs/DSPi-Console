import SwiftUI

/// Design the house curve.
///
/// The curve is edited where it is drawn, and the shape controls sit directly
/// under it so both are in view at once. Points and fit limits are for people
/// who know why they want them, so they stay closed until asked for.
struct RoomCorrectionTargetView: View {
    @ObservedObject var model: RoomCorrectionModel
    @ObservedObject private var design: CorrectionDesign

    @State private var showsLimits = false
    @State private var showsPoints = false
    @State private var selectedAnchor: UUID?
    @State private var newAnchorHz = "1000"
    @State private var newAnchorDb = "0"
    @State private var averages = MeasuredAverages()
    /// Return belongs to the point fields while one of them is being typed in.
    @FocusState private var isTypingPoint: Bool

    init(model: RoomCorrectionModel) {
        self.model = model
        self.design = model.design
    }

    var body: some View {
        RCPage(title: "Target",
               subtitle: "Shape the sound every speaker is corrected towards.") {
            stage
        } content: {
            if let message = design.errorMessage { RCNotice(.warning, message) }
            shapeCard
            RCCard {
                RCDisclosure(title: "Correction limits",
                             detail: String(format: "%.0f%% strength, up to %.0f dB boost",
                                            design.options.strength * 100,
                                            design.options.boostLimitDb),
                             isExpanded: $showsLimits) { limitControls }
            }
            RCCard {
                RCDisclosure(title: "Curve points",
                             detail: design.anchors.isEmpty ? "None" : "\(design.anchors.count)",
                             isExpanded: $showsPoints) { pointControls }
            }
        } bar: {
            Button("Back") { model.step = model.hasCrossoverStep ? .crossover : .measurements }
            Spacer()
            if design.isFitting {
                ProgressView().controlSize(.small)
                RCBarStatus(text: "Calculating")
            } else if model.run.usablePositionCount == 0 {
                RCBarStatus(text: "Measure at least one position first.")
            } else if design.isStale && !design.fits.isEmpty {
                RCBarStatus(text: "Something has changed since this was calculated.")
            }
            Button("Calculate Correction") { recompute() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(isTypingPoint ? nil : .defaultAction)
                .disabled(design.isFitting || model.run.usablePositionCount == 0)
        }
    }

    private func recompute() {
        Task {
            await model.calculateShowingProgress()
            guard !design.fits.isEmpty else { return }
            model.hasUnseenCorrection = true
            model.step = .results
        }
    }

    // MARK: - Graph

    private var stage: some View {
        let channels = model.selectedTargets.sorted()
        return RCStage(axis: FrequencyAxis(frequencies: design.grid.frequencies)) {
            RCChannelPicker(model: model, channels: channels,
                            shown: model.shownChannel(of: channels))
        } trailing: {
            RCLegend(entries: (measuredCurves.isEmpty ? [] : [
                .init(label: "Measured", colour: model.shownChannel(of: channels)
                    .map(model.channelColor) ?? .accentColor)
            ]) + [.init(label: "Target", colour: .primary.opacity(0.85))])
        } plot: {
            InteractiveTargetPlot(design: design, measured: measuredCurves,
                                  zeroDb: model.graphZeroDb,
                                  selectedAnchor: $selectedAnchor)
                .onDeleteCommand { removeSelectedPoint() }
        }
    }

    private func removeSelectedPoint() {
        guard let id = selectedAnchor,
              let anchor = design.anchors.first(where: { $0.id == id }) else { return }
        design.removeAnchor(anchor)
        selectedAnchor = nil
    }

    /// The measured average per selected speaker.
    ///
    /// All of them, not one: a single target has to serve every speaker, so
    /// seeing where they diverge is exactly what informs the choice.
    private var measuredCurves: [InteractiveTargetPlot.Trace] {
        let shown = model.shownChannel(of: model.selectedTargets.sorted())
        return averages.curves(positions: model.run.positions, speakers: model.selectedTargets.sorted(),
                        grid: design.grid)
            .map { .init(values: $0.values, colour: model.channelColor($0.speaker),
                         isShown: $0.speaker == shown) }
    }

    // MARK: - Shape

    private var shapeCard: some View {
        RCCard(title: "Shape") {
            RCInfo(design.preset.explanation + "\n\nA preset replaces the shape. Points you have "
                   + "added to the curve are your own edits and are kept.")
            Picker("Starting point", selection: $design.preset) {
                ForEach(RoomCorrectionCore.TargetPreset.allCases, id: \.self) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            Button("Reset") {
                design.resetCurve()
                selectedAnchor = nil
            }
            .help("Put the shape back to the preset and remove your points")
            .disabled(!design.isEdited)
        } content: {
            HStack(alignment: .top, spacing: 28) {
                VStack(spacing: 6) {
                    slider("Tilt", $design.target.tiltDbPerOctave, -2...0.5, "%.2f dB/oct",
                           "How much the curve falls across the band. This is the single control "
                           + "that most changes how a system sounds.")
                    slider("Bass", $design.target.bassGainDb, -6...12, "%+.1f dB",
                           "Extra weight below the bass frequency, on top of the tilt.")
                    slider("Bass from", $design.target.bassTransitionHz, 40...300, "%.0f Hz",
                           "Where the bass lift takes effect.")
                }
                VStack(spacing: 6) {
                    slider("Shelf width", $design.target.shelfWidthOctaves, 0.5...3, "%.1f oct",
                           "How gradually the bass and treble shelves arrive. Wider is less "
                           + "audible as a transition.")
                    slider("Treble", $design.target.trebleGainDb, -8...6, "%+.1f dB",
                           "Lift or cut above the treble frequency. Cutting here is far more "
                           + "often what a bright room needs.")
                    slider("Treble from", $design.target.trebleTransitionHz, 2000...16000,
                           "%.0f Hz", "Where the treble adjustment begins.")
                }
            }
            HStack(spacing: 10) {
                if let anchor = design.anchors.first(where: { $0.id == selectedAnchor }) {
                    RCNote(String(format: "Point at %.0f Hz, %+.1f dB.",
                                  anchor.freqHz, anchor.gainDb))
                        .fixedSize()
                    Button("Remove Point") { removeSelectedPoint() }
                } else {
                    RCNote("Drag the handles on the graph, or click it to add a point. The "
                           + "shaded edges set where correction stops.")
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 20)
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>,
                        _ format: String, _ help: String) -> some View {
        RCSlider(title: title, value: value, range: range,
                 readout: String(format: format, value.wrappedValue), help: help, labelWidth: 78)
    }

    // MARK: - Limits

    private var limitControls: some View {
        let boosts = design.options.boostLimitDb > 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 28) {
                VStack(spacing: 6) {
                    slider("Strength", Binding(
                        get: { design.options.strength * 100 },
                        set: { design.options.strength = $0 / 100 }), 20...100, "%.0f%%",
                           "How much of the gap between your room and the target to close. "
                           + strengthDescription)
                    slider("Most cut", $design.options.maxCutDb, 3...24, "%.0f dB",
                           "Cutting is cheap: it costs headroom but cannot ask the speaker for "
                           + "anything it cannot give.")
                    slider("Most boost", $design.options.boostLimitDb, 0...12, "%.0f dB",
                           "Boosting asks a driver for output it may not have. Zero means cut "
                           + "only, which no room is harmed by.")
                }
                VStack(spacing: 6) {
                    slider("Boost Q", $design.options.maxBoostQ, 1...8, "%.1f",
                           "How narrow a boosting band may be. Higher reaches into tighter dips. "
                           + "A narrow boost is also more often fighting a cancellation, which is "
                           + "refused separately wherever the seats disagree.")
                        .disabled(!boosts)
                    // Shown as willingness rather than as the floor it sets, so
                    // the slider moves the same way as the effect.
                    slider("Fill dips", Binding(
                        get: { (1 - design.options.boostReliabilityFloor) * 100 },
                        set: { design.options.boostReliabilityFloor = 1 - $0 / 100 }),
                           10...90, "%.0f%%",
                           "How readily a dip is filled. This is the reason a dip you can see goes "
                           + "uncorrected: one the seats disagree about is a cancellation that "
                           + "moves with the microphone, and boosting it spends headroom without "
                           + "filling it for anybody. Raise it to fill more.")
                        .disabled(!boosts)
                    HStack(spacing: 8) {
                        Toggle("Allow shelving filters", isOn: $design.options.allowShelves)
                            .font(.rcBody)
                        Spacer(minLength: 0)
                        RCInfo("Shelves fix a broad tonal tilt with one band where peaking filters "
                               + "would need several, leaving more of them for the room's actual "
                               + "problems.")
                    }
                    .frame(height: 22)
                }
            }
        }
    }

    /// Names what the current setting means, since a percentage on its own does
    /// not tell anyone whether they have gone too far.
    private var strengthDescription: String {
        switch design.options.strength {
        case ..<0.45:
            return "At this setting the correction is a light touch, useful when a full "
                 + "correction measures well but sounds over-processed."
        case ..<0.8:
            return "This is a partial correction, which often keeps more of a speaker's character "
                 + "while still fixing the worst of the room."
        default:
            return "This is a full correction, which is the right default: the calculation already "
                 + "declines to chase what it cannot fix."
        }
    }

    // MARK: - Points

    private var pointControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            RCNote("The points you can drag on the graph, for setting one exactly. Each pulls the "
                   + "curve through one frequency and eases back to the shape either side.")

            ForEach(design.anchors) { anchor in
                HStack(spacing: 10) {
                    Text(String(format: "%.0f Hz", anchor.freqHz))
                        .font(.rcValue)
                        .frame(width: 70, alignment: .leading)
                    Slider(value: Binding(get: { anchor.gainDb },
                                          set: { design.updateAnchor(anchor, gainDb: $0) }),
                           in: -12...12)
                        .controlSize(.small)
                        .frame(maxWidth: 260)
                        .accessibilityLabel(String(format: "Gain at %.0f hertz", anchor.freqHz))
                    Text(String(format: "%+.1f dB", anchor.gainDb))
                        .font(.rcValue)
                        .frame(width: 64, alignment: .trailing)
                    Button("Remove") {
                        design.removeAnchor(anchor)
                        if selectedAnchor == anchor.id { selectedAnchor = nil }
                    }
                    .controlSize(.small)
                    Spacer(minLength: 0)
                }
            }

            HStack(spacing: 6) {
                TextField("Frequency", text: $newAnchorHz)
                    .frame(width: 70)
                    .focused($isTypingPoint)
                    .onSubmit(addTypedPoint)
                Text("Hz").foregroundStyle(Color.rcSecondary)
                TextField("Gain", text: $newAnchorDb)
                    .frame(width: 56)
                    .focused($isTypingPoint)
                    .onSubmit(addTypedPoint)
                    .padding(.leading, 8)
                Text("dB").foregroundStyle(Color.rcSecondary)
                Button("Add Point", action: addTypedPoint)
                .disabled(newPoint == nil)
                .padding(.leading, 8)
                if !design.anchors.isEmpty {
                    Button("Clear All") {
                        design.clearAnchors()
                        selectedAnchor = nil
                    }
                }
                Spacer(minLength: 0)
            }
            .font(.rcBody)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
        }
    }

    private func addTypedPoint() {
        guard let point = newPoint else { return }
        design.addAnchor(freqHz: point.hz, gainDb: point.db)
    }

    private var newPoint: (hz: Double, db: Double)? {
        guard let hz = Double(newAnchorHz), let db = Double(newAnchorDb),
              hz >= design.grid.minHz, hz <= design.grid.maxHz else { return nil }
        return (hz, db)
    }
}

/// The measured averages, kept until the measurements change: smoothing every
/// position again on each step of a drag made the curve lag the pointer.
private final class MeasuredAverages {
    private struct Key: Equatable {
        let positions: [UUID]
        let measurements: Int
        let speakers: [Int]
    }

    private var key: Key?
    private var cached: [(speaker: Int, values: [Double])] = []

    func curves(positions: [MeasurementSession.Position], speakers: [Int],
                grid: RoomCorrectionCore.Grid) -> [(speaker: Int, values: [Double])] {
        let used = positions.filter(\.enabled)
        let key = Key(positions: used.map(\.id),
                      measurements: used.reduce(0) { $0 + $1.measurements.count },
                      speakers: speakers)
        guard key != self.key else { return cached }
        self.key = key
        cached = MeasurementProgress.accumulate(positions: positions, speakers: speakers, grid: grid)
            .compactMap { entry in
                (entry.average ?? entry.positions.first).map { (entry.speakerIndex, $0) }
            }
        return cached
    }
}
