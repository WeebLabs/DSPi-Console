import SwiftUI

/// The capture step: walk the microphone around the room, one position at a
/// time, until there is enough to work with.
///
/// The plan is a suggestion rather than a contract. Stopping after any
/// completed position is a first-class action, not a way out - a user who has
/// captured five good positions should not be made to feel they abandoned
/// something at nine.
struct RoomCorrectionMeasurementsView: View {
    @ObservedObject var model: RoomCorrectionModel
    @ObservedObject private var run: MeasurementRun

    @State private var smoothing: RoomCorrectionCore.Smoothing = .variable
    @State private var confirmsDiscard = false

    init(model: RoomCorrectionModel) {
        self.model = model
        self.run = model.run
    }

    var body: some View {
        RCPage(title: "Measurements",
               subtitle: "Measure each position around the listening area, starting where you sit.") {
            stage
        } content: {
            if let message = run.errorMessage { RCNotice(.warning, message) }
            RCColumns(leadingWidth: 300) {
                captureCard
            } trailing: {
                positionsCard
            }
        } bar: {
            Button("Back") { model.step = .levelCheck }
                .disabled(run.isRunning)
            Spacer()
            Button(model.hasCrossoverStep ? "Continue to Crossover" : "Continue to Target") {
                Task {
                    await run.finish()
                    model.step = model.hasCrossoverStep ? .crossover : .target
                }
            }
            .rcProminent(run.readiness.isEnough)
            .keyboardShortcut(run.readiness.isEnough ? .defaultAction : nil)
            .disabled(run.isRunning || run.usablePositionCount == 0)
        }
        .confirmationDialog("Discard all \(run.positions.count) positions?",
                            isPresented: $confirmsDiscard) {
            Button("Discard", role: .destructive) { discard() }
        } message: {
            Text("They cannot be brought back.")
        }
        .onDisappear {
            // Leaving the step must not leave the device rewired. Restoring is
            // idempotent, so doing it here costs nothing when the run already
            // ended cleanly.
            Task { await run.finish() }
        }
    }

    // MARK: - Graph

    private var stage: some View {
        let speakers = model.selectedTargets.sorted()
        let all = MeasurementProgress.accumulate(positions: run.positions, speakers: speakers,
                                                 grid: model.design.grid, smoothing: smoothing)
        let channel = model.shownChannel(of: speakers)
        let shown = all.first { $0.speakerIndex == channel }
        let colour = channel.map(model.channelColor) ?? .accentColor

        return RCStage(axis: FrequencyAxis(frequencies: model.design.grid.frequencies)) {
            RCChannelPicker(model: model, channels: speakers, shown: channel)
        } trailing: {
            HStack(spacing: 14) {
                if let shown { RCLegend(entries: legend(shown, colour: colour)) }
                Picker("Smoothing", selection: $smoothing) {
                    ForEach(RoomCorrectionCore.Smoothing.allCases, id: \.self) { option in
                        Text("\(option.displayName) smoothing").tag(option)
                    }
                }
                .labelsHidden()
                .frame(width: 152)
                .help("Smoothing affects only what is drawn. The correction is calculated from "
                      + "the unsmoothed measurements.")
            }
        } plot: {
            MeasurementProgressPlot(accumulation: shown,
                                    frequencies: model.design.grid.frequencies,
                                    zeroDb: model.graphZeroDb, colour: colour)
                .overlay {
                    if shown == nil {
                        RCStageMessage(
                            title: run.positions.isEmpty ? "Your room will appear here"
                                               : "No usable measurement of this channel yet",
                            detail: run.positions.isEmpty
                                ? "Put the microphone where you sit and measure the first position."
                                : "Retry it from the list below, or measure another position.")
                    }
                }
        }
    }

    private func legend(_ shown: SpeakerAccumulation, colour: Color) -> [RCLegend.Entry] {
        guard shown.average != nil else { return [.init(label: "Position 1", colour: colour)] }
        return [.init(label: "Positions", colour: .primary.opacity(0.35)),
                .init(label: "Average",
                      colour: colour)]
    }

    // MARK: - Capturing

    /// Always shown, not only while a capture runs: this is where the next
    /// position is named and weighted, so hiding it between captures would
    /// leave the user renaming positions afterwards from memory.
    private var captureCard: some View {
        RCCard(title: run.isRunning ? "Measuring" : "Next position") {
            Text("\(run.usablePositionCount) of \(model.plannedPositions)")
                .font(.rcValue)
                .foregroundStyle(Color.rcSecondary)
        } content: {
            PositionTrack(captured: run.usablePositionCount, planned: model.plannedPositions)

            field("Name") {
                TextField("Position \(run.positions.count + 1)", text: $run.nextPositionName)
                    .textFieldStyle(.roundedBorder)
            }
            field("Place") {
                Picker("Place", selection: $run.nextPositionWeight) {
                    Text("Main listening seat").tag(3.0)
                    Text("Nearby seat").tag(2.0)
                    Text("Elsewhere in the room").tag(1.0)
                }
                .labelsHidden()
                .help("The main seat counts most in the correction.")
            }

            if run.isRunning {
                VStack(alignment: .leading, spacing: 5) {
                    ProgressView(value: run.positionProgress)
                    Text(run.activityDescription(targetName: model.targetName))
                        .font(.rcCaption)
                        .foregroundStyle(Color.rcSecondary)
                }
                Button("Stop") { run.cancel() }
                    .controlSize(.regular)
                    .padding(.leading, 50)
            } else {
                Button(run.positions.isEmpty ? "Measure First Position"
                                             : "Measure Next Position") {
                    run.capture(model: model)
                }
                .rcProminent(!run.readiness.isEnough)
                .controlSize(.regular)
                .padding(.leading, 50)
                .keyboardShortcut(run.readiness.isEnough ? nil : .defaultAction)
                .disabled(!run.canCapture(model: model) || !model.canContinue)
                if model.blockers.isEmpty {
                    RCNote(run.readiness.summary)
                } else {
                    RCSetupBlocker(model: model)
                }
            }
        }
    }

    private func field<Content: View>(_ title: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .foregroundStyle(Color.rcSecondary)
                .frame(width: 42, alignment: .leading)
            content().frame(maxWidth: .infinity)
        }
        .font(.rcBody)
        .disabled(run.isRunning)
    }

    // MARK: - A channel that is much too quiet

    /// Said as soon as the first position shows it. The fix is a gain knob, and
    /// turning one makes everything measured before it wrong.
    @ViewBuilder
    private func quietNotice(_ channels: [ChannelLevels.QuietSpeaker]) -> some View {
        if !channels.isEmpty {
            RCNotice(.warning, channels.map {
                String(format: "%@ plays about %.0f dB quieter than the others.",
                       model.targetName($0.speakerIndex), $0.deficitDb)
            }.joined(separator: " ")
                + " If it has a volume or gain control, turn it up by a little more than that, "
                + "then discard the measurements and start again. Otherwise carry on, and the "
                + "other channels are turned down to match it.")
        }
    }

    /// One position is a minute's work. More than that is worth asking about.
    private func startAgain() {
        if run.positions.count > 1 { confirmsDiscard = true } else { discard() }
    }

    private func discard() {
        Task { await run.startAgain(model: model) }
    }

    // MARK: - What has been captured

    private var positionsCard: some View {
        RCCard(title: "Measured positions") {
            if !run.positions.isEmpty {
                Button("Discard and Start Again") { startAgain() }
                    .disabled(run.isRunning)
            }
        } content: {
            if !run.isRunning { quietNotice(model.quietChannels) }
            if run.positions.isEmpty {
                RCNote("Nothing measured yet. Spread the positions around the listening area. A "
                       + "tight cluster at one seat says less about the room.")
            }
            VStack(spacing: 0) {
                ForEach(Array(run.positions.enumerated()), id: \.element.id) { index, position in
                    if index > 0 { RCDivider() }
                    row(position, at: index)
                }
            }
        }
    }

    private func row(_ position: MeasurementSession.Position, at index: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle(isOn: Binding(get: { position.enabled },
                                     set: { run.setPosition(index, enabled: $0) })) {
                    Text(position.name)
                        .foregroundStyle(position.enabled ? Color.rcPrimary : Color.rcSecondary)
                        .lineLimit(1)
                        .padding(.leading, 4)
                }
                .help("Use this position in the correction")
                .disabled(run.isRunning)
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(place(position.weight))
                    .foregroundStyle(Color.rcSecondary)
                    .frame(width: 66, alignment: .leading)

                Label(position.isComplete ? "\(position.measurements.count) measured"
                                          : "\(position.failures.count) failed",
                      systemImage: position.isComplete ? "checkmark.circle.fill"
                                                       : "exclamationmark.triangle.fill")
                    .labelStyle(StatusLabel(colour: position.isComplete ? .green : .orange))
                    .frame(width: 92, alignment: .leading)

                Button { run.removePosition(at: index) } label: {
                    Image(systemName: "trash").frame(width: 18, height: 18, alignment: .trailing)
                }
                .buttonStyle(.borderless)
                .help("Remove this position")
                .accessibilityLabel("Remove \(position.name)")
                .disabled(run.isRunning)
            }

            // Name what failed and why: "1 failed" on its own tells the user
            // there is a problem without anything they can act on.
            ForEach(position.measurements.filter(needsAttention)) { measurement in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    RCNote("\(model.targetName(measurement.speakerIndex)): "
                           + (measurement.verdict.messages.first ?? "Unusable capture."))
                    Spacer(minLength: 0)
                    Button("Retry") { run.retry(measurement, in: index, model: model) }
                        .disabled(!run.canCapture(model: model) || !model.canContinue)
                }
                .padding(.leading, 24)
            }
        }
        .font(.rcBody)
        .padding(.vertical, 4)
        .frame(minHeight: RCMetrics.row)
    }

    private func place(_ weight: Double) -> String {
        switch weight {
        case 3...: return "Main seat"
        case 2..<3: return "Nearby"
        default: return "Elsewhere"
        }
    }

    /// Failed, or lost some of its bass to noise.
    private func needsAttention(_ measurement: MeasurementSession.SpeakerMeasurement) -> Bool {
        !measurement.verdict.isUsable || measurement.quality.noiseMargin?.reliableFromHz() != nil
    }
}

/// A coloured mark beside ordinary text, so state is never colour alone.
private struct StatusLabel: LabelStyle {
    let colour: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 11)).foregroundStyle(colour)
            configuration.title.foregroundStyle(Color.rcSecondary).lineLimit(1)
        }
    }
}

/// Captured positions against the plan.
///
/// Shows the plan as something being filled rather than a bar to reach: the
/// captured pips stay solid past the planned count rather than the track
/// resetting or clamping, because measuring more than planned is a perfectly
/// reasonable thing to do.
private struct PositionTrack: View {
    let captured: Int
    let planned: Int

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<max(captured, planned), id: \.self) { index in
                Capsule()
                    .fill(index < captured ? Color.accentColor : Color.primary.opacity(0.12))
                    .frame(maxWidth: .infinity)
                    .frame(height: 5)
            }
        }
        .animation(.easeOut(duration: 0.2), value: captured)
        .accessibilityHidden(true)
    }
}
