import SwiftUI

/// Review the correction before writing anything.
///
/// Shows what the room did, what it will do, and what the filters cost. This is
/// the last honest place to decide against applying, so the cautions are on the
/// page rather than behind a disclosure.
struct RoomCorrectionResultsView: View {
    @ObservedObject var model: RoomCorrectionModel
    @ObservedObject private var design: CorrectionDesign
    @ObservedObject private var applyRun: RoomCorrectionApplyRun

    @State private var showsFilters = false
    @State private var showsFixedPole = false

    init(model: RoomCorrectionModel) {
        self.model = model
        self.design = model.design
        self.applyRun = model.applyRun
    }

    private var channel: Int { model.shownChannel(of: design.fittedChannels) ?? 0 }

    var body: some View {
        RCPage(title: "Results",
               subtitle: "What the correction does to each channel."
                   + (applyRun.standing(model) == .notApplied ? " Nothing is on the DSPi yet." : "")) {
            RoomCorrectionPredictedStage(model: model)
        } content: {
            if !design.fittedChannels.isEmpty {
                RCColumns(pairsFrom: 860) {
                    resultCard
                } trailing: {
                    levelsCard
                }
                RCCard { filters }
                RCCard { fixedPole }
            }
        } bar: {
            Button("Back") { model.step = .target }
            Spacer()
            if design.fittedChannels.isEmpty {
                RCBarStatus(text: "Calculate a correction on the Target step first.")
            } else if design.isStale {
                RCBarStatus(text: "Something has changed since this was calculated. Calculate it "
                            + "again on the Target step.", isWarning: true)
            }
            Button("Continue to Apply") { model.step = .apply }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(design.fittedChannels.isEmpty)
        }
    }

    // MARK: - Verdict

    private var resultCard: some View {
        RCCard(title: model.targetName(channel), dot: model.channelColor(channel)) {
            EmptyView()
        } content: {
            if let summary = design.summaries().first(where: { $0.channel == channel }) {
                let isBetter = summary.outcome != .noBenefit
                HStack(alignment: .top, spacing: 12) {
                    RCReading(title: "Closer to target",
                              value: isBetter ? String(format: "%.0f%%", summary.improvementPercent)
                                              : "None",
                              caption: isBetter ? String(format: "%.1f dB better",
                                                         summary.improvementDb)
                                                : "Already on target")
                    RCReading(title: "Filters", value: "\(summary.filterCount)",
                              caption: summary.shelfCount > 0 ? "\(summary.shelfCount) shelving"
                                                              : "All peaking")
                    RCReading(title: "Level taken",
                              value: String(format: "%.1f dB",
                                            summary.trimDb == 0 ? 0 : summary.trimDb),
                              caption: "For headroom")
                }
                RCNote(summary.explanation)
                ForEach(summary.cautions, id: \.self) { RCNotice(.info, $0) }
                if summary.transitionEstimated {
                    RCNote(String(format: "Below about %.0f Hz the room itself dominates, so the "
                                  + "correction there is specific to where you measured. Above "
                                  + "it, the correction is broad.", summary.transitionHz))
                }
                RCNote("The graph shows the corrected curve level with the target, so their "
                       + "shapes compare."
                       + (crossoverText.map { " It leaves out this output's crossover, \($0)." }
                          ?? ""))
            }
        }
    }

    private var crossoverText: String? {
        guard model.mode == .outputChannels else { return nil }
        return CrossoverDisclosure.read(outputIndex: channel,
                                        bands: model.plannedCrossoverBank(channel))?
            .description
    }

    // MARK: - Levels

    private var levelsCard: some View {
        // Settled once. It reads every channel's curves back from the core.
        let levels = model.levels(for: design.fittedChannels)
        return RCCard(title: "Channel levels") {
            Toggle("Match all channels", isOn: $model.matchChannelLevels)
                .font(.rcBody)
                .help("Make every channel play at the same level")
        } content: {
            if model.matchChannelLevels {
                if levels.settings.contains(where: \.isSubwoofer) { subwooferLevel }
                levelTable(levels)
                levelNotes(levels)
            } else {
                RCNote("Your own balance between the channels is kept. Only the level the filters "
                       + "take away is given back.")
            }
        }
    }

    private var subwooferLevel: some View {
        HStack(spacing: 6) {
            RCSlider(title: "Subwoofer", value: $model.subwooferLevelDb, range: -10...10,
                     step: 0.5,
                     readout: model.subwooferLevelDb == 0
                         ? "Matched" : String(format: "%+.1f dB", model.subwooferLevelDb),
                     labelWidth: 70, readoutWidth: 56)
            Button("Reset") { model.subwooferLevelDb = 0 }
                .controlSize(.small)
                .disabled(model.subwooferLevelDb == 0)
        }
    }

    private func levelTable(_ levels: ChannelLevels) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Channel").frame(maxWidth: .infinity, alignment: .leading)
                Text("Headroom").frame(width: 62, alignment: .trailing)
                Text("Match").frame(width: 58, alignment: .trailing)
                Text("Gain change").frame(width: 70, alignment: .trailing)
                Text("Compared over").frame(width: 112, alignment: .trailing)
            }
            .font(.rcColumn)
            .foregroundStyle(Color.rcSecondary)
            .padding(.bottom, 5)

            ForEach(levels.settings) { setting in
                let trim = design.trimDb(channel: setting.speakerIndex)
                RCDivider()
                HStack(spacing: 8) {
                    RCChannelName(name: model.targetName(setting.speakerIndex),
                                  colour: model.channelColor(setting.speakerIndex))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Group {
                        Text(String(format: "%.1f dB", trim))
                            .frame(width: 62, alignment: .trailing)
                        Text(String(format: "%.1f dB", setting.matchDb))
                            .frame(width: 58, alignment: .trailing)
                    }
                    .foregroundStyle(Color.rcSecondary)
                    Text(String(format: "%.1f dB", trim + setting.matchDb))
                        .foregroundStyle(Color.rcPrimary)
                        .frame(width: 70, alignment: .trailing)
                    Text(comparedOver(setting))
                        .foregroundStyle(Color.rcSecondary)
                        .frame(width: 112, alignment: .trailing)
                }
                .font(.rcValue)
                .frame(height: RCMetrics.row)
            }
        }
    }

    private func comparedOver(_ setting: ChannelLevels.Setting) -> String {
        switch setting.basis {
        case .overlap(let band): return range(band)
        case .midrange, .preserved: return range(setting.bandHz)
        case .acrossBands: return "Its own range"
        }
    }

    private func range(_ band: ClosedRange<Double>) -> String {
        String(format: "%.0f-%.0f Hz", band.lowerBound, band.upperBound)
    }

    @ViewBuilder
    private func levelNotes(_ levels: ChannelLevels) -> some View {
        ForEach(levels.quiet) { quiet in
            RCNotice(.warning, String(format: "%@ is %.1f dB quieter than the others. Turning it "
                                      + "up and measuring again would give that volume back.",
                                      model.targetName(quiet.speakerIndex), quiet.deficitDb))
        }
        if levels.outputLostDb > 0.5 {
            RCNote(String(format: "Speakers come down by up to %.1f dB so that every channel can "
                          + "play at the same level.", levels.outputLostDb))
        }
        if levels.settings.contains(where: { $0.isSubwoofer && $0.basis == .acrossBands }),
           levels.settings.contains(where: { !$0.isSubwoofer }) {
            RCNotice(.warning, "The subwoofer and the speakers have almost no frequencies in "
                     + "common, so its level depends on how accurate the microphone is in the "
                     + "bass."
                     + (model.calibration == nil
                        ? " A calibration file for the microphone would help here." : ""))
        }
    }

    // MARK: - Filters

    private var filters: some View {
        let filters = design.filters(channel: channel)
        return RCDisclosure(title: "Filters",
                            detail: "\(filters.count) on \(model.targetName(channel))",
                            isExpanded: $showsFilters) {
            if filters.isEmpty {
                RCNote("No filters were needed.")
            } else {
                VStack(spacing: 0) {
                    filterRow("Type", "Frequency", "Gain", "Q")
                        .font(.rcColumn)
                        .foregroundStyle(Color.rcSecondary)
                        .padding(.bottom, 5)
                    ForEach(Array(filters.enumerated()), id: \.offset) { _, filter in
                        RCDivider()
                        filterRow(filter.type.name,
                                  filter.freq >= 1000
                                      ? String(format: "%.2f kHz", filter.freq / 1000)
                                      : String(format: "%.1f Hz", filter.freq),
                                  String(format: "%+.2f dB", filter.gain),
                                  String(format: "%.3f", filter.q))
                            .font(.rcValue)
                            .foregroundStyle(Color.rcPrimary)
                            .frame(height: RCMetrics.row)
                    }
                }
                .frame(maxWidth: 460)
            }
        }
    }

    private func filterRow(_ type: String, _ frequency: String, _ gain: String,
                           _ q: String) -> some View {
        HStack(spacing: 0) {
            Text(type).frame(maxWidth: .infinity, alignment: .leading)
            Text(frequency).frame(width: 100, alignment: .trailing)
            Text(gain).frame(width: 90, alignment: .trailing)
            Text(q).frame(width: 80, alignment: .trailing)
        }
    }

    // MARK: - Fixed-pole comparison

    /// A research comparison, not a product choice.
    ///
    /// The design this draws cannot be written to a DSPi - the firmware DSP is
    /// a cascade with no accumulator, and the wire carries filter recipes
    /// rather than coefficients - so nothing here changes what Apply would do.
    /// It is here because the firmware question needs real measurements and
    /// this is where they are.
    private var fixedPole: some View {
        RCDisclosure(title: "Fixed-pole comparison", detail: "Research, cannot be applied",
                     isExpanded: $showsFixedPole) {
            Toggle("Design a fixed-pole bank alongside the correction",
                   isOn: $design.comparesFixedPole)
                .font(.rcBody)
            RCNote("Adds a dotted trace to the graph. It cannot be applied: the firmware runs a "
                   + "cascade and takes filter recipes, not coefficients.")

            if design.comparesFixedPole {
                HStack(spacing: 10) {
                    Text("Sections").foregroundStyle(Color.rcSecondary)
                    Picker("Sections", selection: $design.parallelOptions.sections) {
                        ForEach([10, 12, 16, 24, 32, 48], id: \.self) { Text("\($0)").tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 80)
                    RCNote("Ten matches the number of PEQ bands in the hardware.")
                }
                .font(.rcBody)
                if design.isStale {
                    RCNotice(.warning, "Calculate again on the Target step to see it.")
                }
            }

            if let parallel = design.parallelMetrics(channel: channel),
               let real = design.metrics(channel: channel) {
                let isBetter = parallel.reliableWorstPositionRmseDb
                    < real.reliableWorstPositionRmseDb
                HStack(alignment: .top, spacing: 12) {
                    RCReading(title: "Correction error",
                              value: String(format: "%.2f dB", real.reliableWorstPositionRmseDb),
                              caption: "What will be applied")
                    RCReading(title: "Fixed-pole error",
                              value: String(format: "%.2f dB",
                                            parallel.reliableWorstPositionRmseDb),
                              caption: "\(design.parallelSections(channel: channel).count) sections, "
                                  + (isBetter ? "closer" : "no closer"))
                    if let trim = design.parallelTrimDb(channel: channel) {
                        RCReading(title: "Its level cost", value: String(format: "%.1f dB", trim),
                                  caption: trim < -8 ? "Far more than the correction takes"
                                                     : "Preamp it would need",
                                  colour: trim < -8 ? .orange : .rcPrimary)
                    }
                }
                .frame(maxWidth: 560)
            }
        }
    }
}

/// The graph Results and Apply share: the room, the target, and the room once
/// corrected.
struct RoomCorrectionPredictedStage: View {
    @ObservedObject var model: RoomCorrectionModel
    @ObservedObject private var design: CorrectionDesign
    /// Read once, when the step opens, so only a new result settles into place.
    @State private var animates: Bool

    init(model: RoomCorrectionModel) {
        self.model = model
        self.design = model.design
        _animates = State(initialValue: model.hasUnseenCorrection)
    }

    var body: some View {
        let channels = design.fittedChannels
        let channel = model.shownChannel(of: channels)
        let colour = channel.map(model.channelColor) ?? .accentColor
        let comparison = channel.map {
            design.drawnCorrection(design.parallelCurve(channel: $0), channel: $0)
        } ?? []

        RCStage(axis: FrequencyAxis(frequencies: design.grid.frequencies)) {
            RCChannelPicker(model: model, channels: channels, shown: channel)
        } trailing: {
            if channel != nil {
                RCLegend(entries: ResponseComparisonPlot.legend(colour: colour,
                                                                hasComparison: !comparison.isEmpty))
            }
        } plot: {
            ResponseComparisonPlot(
                measured: channel.map { design.curve(.powerAverage, channel: $0) } ?? [],
                target: channel.map { design.drawnTarget(channel: $0) } ?? [],
                correction: channel.map {
                    design.drawnCorrection(design.curve(.correction, channel: $0), channel: $0)
                } ?? [],
                comparison: comparison,
                frequencies: design.grid.frequencies,
                zeroDb: model.graphZeroDb,
                colour: colour,
                animates: animates)
                .overlay {
                    if channel == nil {
                        if model.applyRun.standing(model).isOnDevice {
                            RCStageMessage(title: "The last correction is still on the DSPi",
                                           detail: "Its measurements were discarded, so there is "
                                               + "nothing to draw.")
                        } else {
                            RCStageMessage(title: "No correction yet",
                                           detail: "Calculate one on the Target step to see what "
                                               + "it does to your room.")
                        }
                    }
                }
        }
        .onAppear { model.hasUnseenCorrection = false }
    }
}
