import SwiftUI

/// Where the speakers hand the bass to the subwoofer.
///
/// Sits between measuring and calculating because it needs the first and
/// decides the second: the frequency comes from what each speaker was found to
/// play, and each one is then only corrected over what it will be asked for.
struct RoomCorrectionCrossoverView: View {
    @ObservedObject var model: RoomCorrectionModel
    /// Return belongs to the frequency while it is being typed.
    @State private var isTyping = false

    private static let range = 40.0...200.0

    /// The frequency to go back to when switching between the two choices.
    private var frequency: Double {
        if case .set(let hz) = model.plannedCrossover { return hz }
        return model.crossoverSuggestion?.hz ?? 80
    }

    private var isSetting: Bool {
        if case .set = model.plannedCrossover { return true }
        return false
    }

    private var outputs: [Int] { model.selectedTargets.sorted() }

    var body: some View {
        RCPage(title: "Crossover",
               subtitle: "Choose where the speakers hand the bass to the subwoofer.") {
            stage
        } content: {
            RCColumns {
                choiceCard
            } trailing: {
                outputsCard
            }
        } bar: {
            Spacer()
            Button("Continue to Target") { model.step = .target }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(isTyping ? nil : .defaultAction)
        }
        .onPreferenceChange(RCTypingKey.self) { isTyping = $0 }
    }

    // MARK: - Graph

    private var stage: some View {
        let frequencies = model.run.session.grid.frequencies
        let shown = model.shownChannel(of: outputs)
        let traces = outputs.compactMap { output in
            model.average(output).map { average in
                CrossoverPlot.Trace(
                    output: output, colour: model.channelColor(output),
                    measured: average,
                    crossed: zip(average, CrossoverPlan.responseDb(
                        model.plannedCrossoverBank(output), frequencies: frequencies,
                        limitDb: 100)).map(+))
            }
        }
        return RCStage(axis: FrequencyAxis(frequencies: frequencies)) {
            RCChannelPicker(model: model, channels: outputs, shown: shown)
        } trailing: {
            RCLegend(entries: [.init(label: "Measured", colour: .primary.opacity(0.35)),
                               .init(label: "With crossover", colour: .primary.opacity(0.85))])
        } plot: {
            CrossoverPlot(traces: traces, shown: shown, frequencies: frequencies,
                          zeroDb: model.graphZeroDb,
                          crossoverHz: isSetting ? frequency : nil,
                          range: Self.range) { model.setCrossover(.set(hz: $0)) }
                .overlay {
                    if traces.isEmpty {
                        RCStageMessage(title: "Nothing measured yet",
                                       detail: "Measure at least one position to see where the "
                                           + "speakers and the subwoofer meet.",
                                       action: "Go to Measurements") {
                            model.step = .measurements
                        }
                    }
                }
        }
    }

    // MARK: - Choosing

    private var choiceCard: some View {
        RCCard(title: "Crossover frequency") {
            RCInfo("The speakers were measured without their crossovers. Each one is corrected "
                   + "only over the range it will play. Nothing changes on the device until you "
                   + "apply.")
        } content: {
            if model.crossoverOutputs.isEmpty {
                RCNote(model.selectedSubwoofers.isEmpty
                       ? "No subwoofer is selected, so there is nothing to hand the bass over "
                         + "to. Every output keeps the crossover it has."
                       : "None of the selected speakers shares an input with a subwoofer in the "
                         + "matrix mixer, so taking the bass off them would lose it. Every "
                         + "output keeps the crossover it has.")
            } else {
                HStack(spacing: 8) {
                    Picker("Crossover", selection: Binding(
                        get: { isSetting },
                        set: { model.setCrossover($0 ? .set(hz: frequency) : .keep) })) {
                        Text("One frequency").tag(true)
                        Text("Keep mine").tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    Spacer(minLength: 0)
                    if isSetting {
                        // The line on the graph sets it. This is for an exact one.
                        RCNumberField(title: "Crossover frequency in hertz",
                                      value: Binding(get: { frequency },
                                                     set: { model.setCrossover(.set(hz: $0)) }),
                                      range: Self.range, format: "%.0f")
                        Text("Hz").font(.rcBody).foregroundStyle(Color.rcSecondary)
                    }
                }
                .frame(height: 22)
                suggestion
            }
        }
    }

    @ViewBuilder
    private var suggestion: some View {
        if let suggestion = model.crossoverSuggestion {
            let isUsed = isSetting && suggestion.hz == frequency
            RCNotice(.info, String(format: "Your speakers play well down to about %.0f Hz and the "
                                   + "subwoofer up to about %.0f Hz.",
                                   suggestion.speakersReachHz, suggestion.subwoofersReachHz),
                     action: isUsed ? nil : String(format: "Use %.0f Hz", suggestion.hz)) {
                model.setCrossover(.set(hz: suggestion.hz))
            }
            if suggestion.leavesAGap {
                RCNotice(.warning, "The speakers and the subwoofer barely overlap, so there may "
                         + "be a dip where they meet. If the subwoofer has its own low-pass "
                         + "filter, turn it off or up as far as it goes, then measure again.")
            }
            if isSetting, frequency < suggestion.speakersReachHz {
                RCNotice(.warning, String(format: "At %.0f Hz the speakers are still being asked "
                                          + "for bass they do not play well.", frequency))
            }
        } else {
            RCNote("Measure at least one position to get a suggestion.")
        }
    }

    // MARK: - Outputs

    private var outputsCard: some View {
        // With nothing to say in the middle column, the last one gets its room.
        let hasNone = outputs.allSatisfy { describe($0, model.liveCrossover($0)) == "None" }
        return RCCard("Each output") {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Output")
                    Text("Now")
                    Text("After applying")
                }
                .font(.rcColumn)
                .foregroundStyle(Color.rcSecondary)

                ForEach(outputs, id: \.self) { output in
                    let now = describe(output, model.liveCrossover(output))
                    let after = describe(output, model.plannedCrossoverBank(output))
                    RCDivider()
                    GridRow {
                        RCChannelName(name: model.speakerName(output),
                                      colour: model.channelColor(output))
                            .frame(minWidth: 60, maxWidth: 110, alignment: .leading)
                        Text(now)
                            .foregroundStyle(Color.rcSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(after)
                            .foregroundStyle(after == now ? Color.rcSecondary : Color.rcPrimary)
                            .fixedSize(horizontal: hasNone, vertical: false)
                            .frame(maxWidth: hasNone ? nil : .infinity, alignment: .leading)
                    }
                    .font(.rcBody)
                }
            }
        }
    }

    private func describe(_ output: Int, _ bands: [FilterParams]) -> String {
        CrossoverDisclosure.read(outputIndex: output, bands: bands)?.description ?? "None"
    }
}

/// Every output as measured and as it will play, with the handover on a line
/// that can be dragged.
private struct CrossoverPlot: View {
    struct Trace: Identifiable {
        let output: Int
        let colour: Color
        let measured: [Double]
        let crossed: [Double]
        var id: Int { output }
    }

    let traces: [Trace]
    /// Drawn at full strength, with the others behind it.
    let shown: Int?
    let frequencies: [Double]
    let zeroDb: Double
    let crossoverHz: Double?
    let range: ClosedRange<Double>
    let move: (Double) -> Void

    @State private var isActive = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let axis = FrequencyAxis(frequencies: frequencies)
            let scale = FrequencyPlotScale(zero: zeroDb)
            ZStack {
                FrequencyPlotBackground(axis: axis, scale: scale)
                Group {
                    ForEach(traces) { trace in
                        axis.path(trace.measured, scale: scale, in: size)
                            .stroke(trace.colour.opacity(trace.output == shown ? 0.45 : 0.22),
                                    lineWidth: 1.25)
                    }
                    ForEach(traces.sorted { $1.output == shown && $0.output != shown }) { trace in
                        axis.path(trace.crossed, scale: scale, in: size)
                            .stroke(trace.colour.opacity(trace.output == shown ? 1 : 0.5),
                                    style: StrokeStyle(lineWidth: trace.output == shown ? 2.25 : 1.75,
                                                       lineJoin: .round))
                    }
                }
                .clipped()
                if let crossoverHz, !traces.isEmpty {
                    marker(crossoverHz, x: axis.x(forHz: crossoverHz, in: size.width),
                           height: size.height)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("plot"))
                            .onChanged { value in
                                isActive = true
                                let hz = axis.hz(forX: value.location.x, in: size.width)
                                let stepped = (hz / 5).rounded() * 5
                                move(min(max(stepped, range.lowerBound), range.upperBound))
                            }
                            .onEnded { _ in isActive = false })
                }
            }
            .coordinateSpace(name: "plot")
        }
    }

    private func marker(_ hz: Double, x: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .top) {
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: isActive ? 2 : 1.5, height: height)
            Text(String(format: "%.0f Hz", hz))
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor))
                .fixedSize()
        }
        .frame(width: 60, height: height)
        .contentShape(Rectangle())
        .onHover { $0 ? NSCursor.resizeLeftRight.set() : NSCursor.arrow.set() }
        .position(x: x, y: height / 2)
        .accessibilityLabel("Crossover frequency")
        .accessibilityValue(String(format: "%.0f hertz", hz))
    }
}
