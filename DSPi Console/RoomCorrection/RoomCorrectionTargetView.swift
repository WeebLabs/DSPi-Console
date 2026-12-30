import SwiftUI

/// Design the house curve.
///
/// The curve is edited where it is drawn. Under it are the two things no handle
/// can show, and the exact values of the ones that can be dragged. Fit limits
/// are for people who know why they want them, so they stay closed until asked
/// for.
struct RoomCorrectionTargetView: View {
    @ObservedObject var model: RoomCorrectionModel
    @ObservedObject private var design: CorrectionDesign

    @State private var showsLimits = false
    @State private var selectedAnchor: UUID?
    @State private var averages = MeasuredAverages()
    /// Return belongs to the number fields while one of them is being typed in.
    @State private var isTyping = false

    init(model: RoomCorrectionModel, selectedAnchor: UUID? = nil) {
        self.model = model
        self.design = model.design
        _selectedAnchor = State(initialValue: selectedAnchor)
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
        } bar: {
            Spacer()
            if model.run.usablePositionCount == 0 {
                RCBarStatus(text: "Measure at least one position first.")
                Button("Go to Measurements") { model.step = .measurements }
            } else {
                if design.isFitting {
                    ProgressView().controlSize(.small)
                    RCBarStatus(text: "Calculating")
                } else if design.isStale && !design.fits.isEmpty {
                    RCBarStatus(text: "Something has changed since this was calculated.")
                }
                Button("Calculate Correction") { recompute() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(isTyping ? nil : .defaultAction)
                    .disabled(design.isFitting)
            }
        }
        .onPreferenceChange(RCTypingKey.self) { isTyping = $0 }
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
                    exact("Bass", $design.target.bassGainDb, -12...15,
                          $design.target.bassTransitionHz, 30...400,
                          "Lifts or cuts everything below this frequency, on top of the tilt. "
                          + "The same as dragging Bass on the graph.")
                }
                VStack(spacing: 6) {
                    slider("Shelf width", $design.target.shelfWidthOctaves, 0.5...3, "%.1f oct",
                           "How gradually the bass and treble shelves arrive. Wider is less "
                           + "audible as a transition.")
                    exact("Treble", $design.target.trebleGainDb, -12...12,
                          $design.target.trebleTransitionHz, 1500...16000,
                          "Lifts or cuts everything above this frequency. Cutting here is far "
                          + "more often what a bright room needs. The same as dragging Treble on "
                          + "the graph.")
                }
            }
            if let anchor = design.anchors.first(where: { $0.id == selectedAnchor }) {
                pointRow(anchor)
            } else {
                RCNote("Drag the handles on the graph, or click it to add a point. The shaded "
                       + "edges set where correction stops.")
                    .frame(minHeight: 22)
            }
        }
    }

    /// The point selected on the graph, in the columns of the rows above it.
    private func pointRow(_ anchor: CorrectionDesign.Anchor) -> some View {
        HStack(spacing: 8) {
            Text("Point")
                .foregroundStyle(Color.rcSecondary)
                .frame(width: Self.labelWidth, alignment: .leading)
            values("Point", Binding(
                get: { design.curveValue(of: anchor) },
                set: { design.moveAnchor(anchor, toHz: anchor.freqHz, curveValueDb: $0) }),
                   -24...24, Binding(
                get: { anchor.freqHz },
                set: { design.moveAnchor(anchor, toHz: $0,
                                         curveValueDb: design.curveValue(of: anchor)) }),
                   design.grid.minHz...design.grid.maxHz)
            Button("Remove") { removeSelectedPoint() }
                .padding(.leading, 6)
            Spacer(minLength: 0)
        }
        .font(.rcBody)
        .frame(height: 22)
        // Another point is another pair of fields, not new text in these.
        .id(anchor.id)
    }

    private static let labelWidth: CGFloat = 66

    /// The numbers behind a handle, for setting it exactly.
    private func exact(_ title: String, _ gain: Binding<Double>, _ gains: ClosedRange<Double>,
                       _ hz: Binding<Double>, _ band: ClosedRange<Double>,
                       _ help: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .foregroundStyle(Color.rcSecondary)
                .frame(width: Self.labelWidth, alignment: .leading)
            values(title, gain, gains, hz, band)
            Spacer(minLength: 0)
            RCInfo(help)
        }
        .font(.rcBody)
        .frame(height: 22)
    }

    private func values(_ title: String, _ gain: Binding<Double>, _ gains: ClosedRange<Double>,
                        _ hz: Binding<Double>, _ band: ClosedRange<Double>) -> some View {
        HStack(spacing: 6) {
            RCNumberField(title: "\(title) gain in decibels", value: gain, range: gains,
                          format: "%+.1f")
            Text("dB at").foregroundStyle(Color.rcSecondary)
            RCNumberField(title: "\(title) frequency in hertz", value: hz, range: band,
                          format: "%.0f", width: 50)
            Text("Hz").foregroundStyle(Color.rcSecondary)
        }
        .fixedSize()
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>,
                        _ format: String, _ help: String) -> some View {
        RCSlider(title: title, value: value, range: range,
                 readout: String(format: format, value.wrappedValue), help: help, labelWidth: Self.labelWidth)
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
