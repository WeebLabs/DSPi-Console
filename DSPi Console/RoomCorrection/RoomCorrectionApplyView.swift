import SwiftUI

/// Write the correction, then prove it took.
///
/// The screen states what changes before it changes anything. Spec section 5:
/// "A user should never reach the Apply screen unsure of what is about to
/// change." That matters most for the PEQ ownership warning, since the
/// correction replaces the whole ordinary bank of every destination channel.
struct RoomCorrectionApplyView: View {
    @ObservedObject var model: RoomCorrectionModel
    @ObservedObject private var design: CorrectionDesign

    @ObservedObject private var applyRun: RoomCorrectionApplyRun
    /// For when it has finished putting the device back.
    @ObservedObject private var run: MeasurementRun

    init(model: RoomCorrectionModel) {
        self.model = model
        self.design = model.design
        self.applyRun = model.applyRun
        self.run = model.run
    }

    private var isOnDevice: Bool { applyRun.standing(model).isOnDevice }

    private var hasDevice: Bool { model.vm.selectedDevice != nil }

    /// Whether applying would write anything that is not there already.
    /// Bringing a bypassed correction back is the Listen switch's job.
    private var hasNews: Bool {
        !isOnDevice || applyRun.comparison?.failure != nil || !applyRun.isCurrent(model)
    }

    /// Said before it happens, because the links are the user's own.
    private var unlinking: String? {
        let channels = model.vm.links.losingEQ(for: applyRun.plans(model))
        guard !channels.isEmpty else { return nil }
        let names = Set(channels).sorted().map(model.vm.linkChannelName)
        return "\(ListFormatter.localizedString(byJoining: names)) share their EQ now. Applying "
            + "gives each channel its own, so their EQ will no longer be linked."
    }

    var body: some View {
        RCPage(title: "Apply & Verify",
               subtitle: "Write the correction to the DSPi, hear it, then measure that it worked.") {
            stage
        } content: {
            if !design.fittedChannels.isEmpty {
                RCStaleNotice(model: model)
                outcome
                if isOnDevice {
                    // The answer, once there is one, ahead of the asking.
                    if !applyRun.results.isEmpty { resultCard }
                    RCColumns {
                        listenCard
                    } trailing: {
                        verifyCard
                    }
                }
                channelsCard
            } else if isOnDevice {
                // Its measurements are gone, but it can still be switched out.
                listenCard
            }
        } bar: {
            let standing = applyRun.standing(model)
            let isDue = !design.isStale && hasNews
            Spacer()
            if case .applying(let channel, _) = applyRun.state {
                ProgressView().controlSize(.small)
                RCBarStatus(text: "Writing \(model.targetName(channel))")
            } else if !hasDevice, !design.fittedChannels.isEmpty {
                RCBarStatus(text: "No DSPi is connected.", isWarning: true)
            } else if standing == .outOfDate, !design.isStale {
                RCBarStatus(text: "Something has changed since this was applied.",
                            isWarning: true)
            }
            Button(!isOnDevice ? "Apply to DSPi" : hasNews ? "Apply Again" : "Applied") {
                applyRun.apply(model)
            }
                .rcProminent(isDue)
                .keyboardShortcut(isDue ? .defaultAction : nil)
                .disabled(applyRun.selected.isEmpty || design.fittedChannels.isEmpty
                          || !isDue || applyRun.isBusy || run.holdsDevice || !hasDevice)
        }
        .onAppear {
            // Everything measured is selected by default; any subset may be
            // applied (spec section 5).
            if applyRun.selected.isEmpty { applyRun.selected = Set(design.fittedChannels) }
        }
    }

    // MARK: - Graph

    /// What is predicted, until there is a measurement of what happened.
    @ViewBuilder
    private var stage: some View {
        let channels = isOnDevice ? applyRun.results.map(\.speakerIndex) : []
        if let channel = model.shownChannel(of: channels),
           let shown = applyRun.results.first(where: { $0.speakerIndex == channel }) {
            let colour = model.channelColor(channel)
            let offset = design.offsetToTarget(shown.predictedDb, channel: channel)
            RCStage(axis: FrequencyAxis(frequencies: design.grid.frequencies)) {
                RCChannelPicker(model: model, channels: channels, shown: channel)
            } trailing: {
                RCLegend(entries: VerificationPlot.legend(colour: colour))
            } plot: {
                VerificationPlot(measured: shown.measuredDb.map { $0 + offset },
                                 predicted: shown.predictedDb.map { $0 + offset },
                                 target: design.drawnTarget(channel: channel),
                                 frequencies: design.grid.frequencies,
                                 zeroDb: model.graphZeroDb, colour: colour)
            }
        } else {
            RoomCorrectionPredictedStage(model: model)
        }
    }

    // MARK: - What will change

    private var destinationWord: String {
        model.mode == .inputChannels ? "input" : "output"
    }

    private var isSplittingCrossover: Bool {
        let changing = design.fittedChannels.filter { model.crossoverToWrite($0) != nil }
        let selected = changing.filter(applyRun.selected.contains)
        return !selected.isEmpty && selected.count < changing.count
    }

    private var channelsCard: some View {
        // Settled once. It reaches into the core for every fitted channel, so
        // reading it per row would repeat that work for each one.
        let applying = applyRun.plans(model)
        let hottest = applying.filter(\.runsHot).map(\.internalPeakDb).max()
        // What the crossover column is for. Without a change there is nothing
        // to say in it.
        let changesCrossover = design.fittedChannels.contains { model.crossoverToWrite($0) != nil }
        return RCCard(title: "Channels") {
            RCInfo("Headroom is what this channel's filters need. Match is what "
                   + (model.matchChannelLevels
                      ? "brings it to the same level as the others."
                      : "keeps your balance between the channels.")
                   + " Gain change is what the \(destinationWord) gain moves by. It only ever goes down."
                   + "\n\nNothing is saved to the preset. If the write does not read back "
                   + "correctly, the original banks are restored."
                   + (hottest.map { "\n\n" + hotText($0) } ?? ""))
        } content: {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Channel").frame(maxWidth: .infinity, alignment: .leading)
                    if changesCrossover {
                        Text("New crossover").frame(width: 136, alignment: .leading)
                    }
                    Text("Bands").frame(width: 60, alignment: .trailing)
                    Text("Headroom").frame(width: 62, alignment: .trailing)
                    Text("Match").frame(width: 62, alignment: .trailing)
                    Text("Gain change").frame(width: 70, alignment: .trailing)
                }
                .font(.rcColumn)
                .foregroundStyle(Color.rcSecondary)
                .padding(.bottom, 5)

                ForEach(design.fittedChannels, id: \.self) { speaker in
                    RCDivider()
                    // An unselected channel is not part of the match, so it has
                    // no figures to show.
                    channelRow(speaker, applied: applying.first { $0.speakerIndex == speaker },
                               changesCrossover: changesCrossover)
                }
            }

            // Next to what it is about, and above the fold: this is the part
            // that cannot be undone by unticking something afterwards.
            if !isOnDevice {
                RCNotice(.warning, "All ten PEQ bands on each selected \(destinationWord) are replaced, "
                         + "not merged with the filters you have there now."
                         + (model.mode == .inputChannels
                            ? " Input banks are where tone controls and house EQ usually live." : ""))
            }
            if let unlinking {
                RCNotice(.warning, unlinking)
            }
            if isSplittingCrossover {
                RCNotice(.warning, "Not every output the new crossover belongs to is selected. The "
                         + "speakers and the subwoofer need it together.")
            }
            if let hottest, hottest > ChannelApplyPlan.hotWarningDb {
                RCNotice(.warning, hotText(hottest) + " That is close enough to the limit to be "
                         + "worth correcting at the input instead, where the attenuation lands "
                         + "before the filters.")
            }
        }
    }

    private func hotText(_ peak: Double) -> String {
        String(format: "An output's gain sits after its EQ, so the filters themselves reach "
               + "%.1f dB on the way through even though the output stays under the ceiling. "
               + "Whether the DSP saturates in between has not been measured on this firmware.",
               peak)
    }

    private func channelRow(_ speaker: Int, applied: ChannelApplyPlan?,
                            changesCrossover: Bool) -> some View {
        let crossover = applied?.crossover.map {
            CrossoverDisclosure.read(outputIndex: speaker, bands: $0.bands)?.description ?? "None"
        } ?? (applied == nil ? "-" : "Unchanged")
        func db(_ value: Double?) -> String { value.map { String(format: "%.1f dB", $0) } ?? "-" }
        return HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { applyRun.selected.contains(speaker) },
                set: { isOn in
                    if isOn { applyRun.selected.insert(speaker) }
                    else { applyRun.selected.remove(speaker) }
                })) {
                RCChannelName(name: model.targetName(speaker), colour: model.channelColor(speaker))
                    .padding(.leading, 4)
            }
            .disabled(applyRun.isBusy)
            .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if changesCrossover {
                    Text(crossover)
                        .lineLimit(1)
                        .help(crossover)
                        .frame(width: 136, alignment: .leading)
                }
                Text("\(design.filters(channel: speaker).count) of "
                     + "\(CorrectionDesign.bandsPerBank)")
                    .frame(width: 60, alignment: .trailing)
                Text(db(applied?.trimDb)).frame(width: 62, alignment: .trailing)
                Text(db(applied.map { $0.matchDb + $0.residualDb }))
                    .frame(width: 62, alignment: .trailing)
            }
            .foregroundStyle(Color.rcSecondary)
            Text(db(applied.map { Double($0.compensationDb) }))
                .foregroundStyle(Color.rcPrimary)
                .frame(width: 70, alignment: .trailing)
        }
        .font(.rcValue)
        .frame(height: RCMetrics.row)
    }

    // MARK: - Outcome

    @ViewBuilder
    private var outcome: some View {
        switch applyRun.state {
        case .idle, .applying, .applied:
            switch applyRun.standing(model) {
            case .current:
                let isUnsaved = model.vm.hasUnsavedChanges
                RCNotice(.success, "Written and read back correctly."
                         + (isUnsaved ? " It is not in the preset yet." : ""),
                         action: isUnsaved ? "Save Preset" : nil) {
                    PresetActions.save(model.vm)
                }
            case .replaced:
                RCNotice(.warning, "The filters or gains on the DSPi have changed since this was "
                         + "written. Apply it again to put it back.")
            case .disconnected where hasDevice:
                RCNotice(.info, "This was written to another DSPi, not the one connected now.")
            case .notApplied, .disconnected, .bypassed, .outOfDate:
                EmptyView()
            }
        case .rolledBack(let reason):
            RCNotice(.warning, reason + " Every channel was restored to what it held before, "
                     + "including any that wrote successfully.")
        case .refused(let reason):
            RCNotice(.error, reason + " Nothing was written.")
        }
    }

    private var listenCard: some View {
        RCCard("Listen") {
            if let comparison = applyRun.comparison {
                CompareControl(comparison: comparison, isBusy: applyRun.isBusy || run.holdsDevice || !hasDevice)
            } else {
                RCNote("The comparison is not available.")
            }
        }
    }

    // MARK: - Verification

    private var verifyCard: some View {
        RCCard("Measure the result") {
            RCNote("Put the microphone back at the first position. Each channel is swept once with the "
                   + "correction running, and compared with the prediction.")

            HStack(spacing: 10) {
                if case .sweeping(let speaker, let done, let total) = applyRun.verifyState {
                    Button("Stop") { applyRun.stopVerifying(model) }
                        .controlSize(.regular)
                    ProgressView().controlSize(.small)
                    RCNote("Sweeping \(model.targetName(speaker)), \(done + 1) of \(total)")
                } else {
                    let isFirst = applyRun.results.isEmpty
                    let isDue = isFirst && applyRun.standing(model) == .current
                    Button(isFirst ? "Verify Correction" : "Verify Again") {
                        applyRun.verify(model)
                    }
                    .controlSize(.regular)
                    .rcProminent(isDue)
                    .keyboardShortcut(isDue ? .defaultAction : nil)
                    .disabled(applyRun.isBusy || !hasDevice || model.microphone == nil
                              || applyRun.isBypassed)
                    if hasDevice, model.microphone != nil, applyRun.isBypassed {
                        // Sweeping now would measure the bypassed system and
                        // report the correction as having done nothing.
                        RCNote("The correction is bypassed. Turn it back on first.")
                    }
                }
            }

            if model.microphone == nil {
                RCNotice(.warning, "No microphone is selected.", action: "Go to Setup") {
                    model.step = .setup
                }
                .disabled(applyRun.isBusy)
            }
            if case .failed(let reason) = applyRun.verifyState { RCNotice(.warning, reason) }
            if !applyRun.residual.isEmpty, applyRun.results.isEmpty {
                RCNote("The levels have been evened out. Verify again to check them.")
            }
        }
    }

    /// Every channel at once, so one that failed cannot sit behind another's
    /// green tick.
    private var resultCard: some View {
        RCCard("What was measured") {
            // What it comes to, ahead of the figures behind it.
            ForEach(applyRun.results.filter { !$0.agreesWithPrediction }) { result in
                RCNotice(.warning, "\(model.targetName(result.speakerIndex)): \(result.summary)")
            }
            if let agreement = applyRun.levelAgreement { levelReport(agreement) }
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("Channel").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Response").frame(width: 190, alignment: .leading)
                    Text("Level against the others").frame(width: 130, alignment: .trailing)
                }
                .font(.rcColumn)
                .foregroundStyle(Color.rcSecondary)
                .padding(.bottom, 5)
                ForEach(applyRun.results) { result in
                    RCDivider()
                    resultRow(result)
                }
            }
        }
    }

    private func resultRow(_ result: VerificationResult) -> some View {
        let isGood = result.agreesWithPrediction
        let deviation = applyRun.levelAgreement?.deviations
            .first { $0.speakerIndex == result.speakerIndex }?.deviationDb
        return HStack(spacing: 12) {
            RCChannelName(name: model.targetName(result.speakerIndex),
                          colour: model.channelColor(result.speakerIndex))
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Image(systemName: isGood ? "checkmark.circle.fill"
                                         : "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(isGood ? Color.green : .orange)
                Text(String(format: "%.1f dB from predicted", result.rmsDeviationDb))
            }
            .frame(width: 190, alignment: .leading)
            Text(deviation.map { String(format: "%+.2f dB", $0) } ?? "-")
                .frame(width: 130, alignment: .trailing)
        }
        .font(.rcValue)
        .foregroundStyle(Color.rcPrimary)
        .frame(height: RCMetrics.row)
    }

    /// Whether the channels came out level with each other.
    ///
    /// Said separately from the response because it answers a different
    /// question: a correction can have the right shape and the wrong balance.
    @ViewBuilder
    private func levelReport(_ agreement: LevelAgreement) -> some View {
        if agreement.passes {
            RCNotice(.success, agreement.summary)
        } else if !applyRun.residual.isEmpty {
            // Adjusted once already, so what is left is noise.
            RCNotice(.info, String(format: "Channels differ by up to %.2f dB after being evened "
                                   + "out, which is as close as measuring can bring them.",
                                   agreement.worstDeviationDb))
        } else {
            let canFix = agreement.isRetryable && !applyRun.isBusy && !applyRun.isBypassed
            RCNotice(.warning, agreement.summary,
                     action: canFix ? "Even Out the Levels" : nil) {
                applyRun.evenOutLevels(model)
            }
        }
    }
}

// MARK: - Comparison

/// Switch the correction in and out without changing the volume.
///
/// Both halves move together: the bands and the destination gain. Turning only
/// the bands off would leave the level where the correction put it, and the
/// louder side of an unmatched comparison always sounds better, whichever side
/// it happens to be.
///
/// Its own view because the comparison is a reference type created after the
/// write lands, and the switch has to follow its published state.
private struct CompareControl: View {
    @ObservedObject var comparison: CorrectionComparison
    /// Whether something else is using the device.
    let isBusy: Bool

    var body: some View {
        Picker("Playing", selection: Binding(
            get: { comparison.isBypassWanted },
            set: { bypassed in Task { await comparison.setBypassed(bypassed) } })) {
            Text("Corrected").tag(false)
            Text("Bypassed").tag(true)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
        .disabled(!comparison.canCompare || isBusy)

        RCNote("Switches the filters out at a matched level, so you hear the difference in shape "
               + "and not in volume. The DSPi stays the way you leave it.")
        if let failure = comparison.failure { RCNotice(.warning, failure) }
    }
}
