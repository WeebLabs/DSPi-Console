import AppKit
import SwiftUI

/// What to measure, and what to measure it with.
struct RoomCorrectionSetupView: View {
    @ObservedObject var model: RoomCorrectionModel
    @ObservedObject private var run: MeasurementRun

    @State private var showsUnavailable = false

    init(model: RoomCorrectionModel) {
        self.model = model
        self.run = model.run
    }

    /// The type and crossovers have to go on describing what was measured.
    private var isLocked: Bool { !run.positions.isEmpty }

    var body: some View {
        RCPage(title: "Setup", subtitle: "Choose the microphone and the channels to correct.") {
            RCColumns {
                deviceCard
            } trailing: {
                microphoneCard
            }
            channelsCard
            positionsCard
        } bar: {
            Spacer()
            // One at a time: the next is named once this one is settled.
            if let first = model.blockers.first {
                RCBarStatus(text: first, isWarning: true)
            }
            Button("Continue to Level Check") { model.step = .levelCheck }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canContinue)
        }
    }

    // MARK: - Device

    private var deviceCard: some View {
        RCCard("DSPi") {
            if let device = model.vm.selectedDevice {
                RCRow("Device") {
                    Circle().fill(.green).frame(width: 6, height: 6)
                    Text(device.serial.isEmpty ? "Connected" : device.serial)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                RCRow("Processor") { Text(model.vm.platformName) }
                RCRow("Sample rate") {
                    Text(model.vm.telemetry.sampleRateHz > 0 ? "\(model.vm.telemetry.sampleRateHz) Hz" : "Unknown")
                        .monospacedDigit()
                }
            } else {
                RCNotice(.warning, "No DSPi is connected.")
            }

            if let playback = model.playbackDevice {
                // Stated as fact, not as something to change here: the
                // configured CoreAudio mode is the user's deliberate choice.
                RCRow("Plays as") {
                    Text("\(playback.name) (\(playback.outputChannels) ch)")
                        .lineLimit(2)
                        .help("\(playback.name), \(playback.outputChannels) channels at "
                              + "\(Int(playback.nominalSampleRate)) Hz")
                }
            } else if model.isDeviceConnected {
                RCNotice(.warning, "The DSPi is not available as an audio output device. "
                         + "Room correction plays its sweeps through it.")
            }
        }
    }

    // MARK: - Microphone

    private var microphoneCard: some View {
        RCCard("Microphone") {
            if !model.micPermission.canRecord,
               let explanation = model.micPermission.explanation {
                if model.micPermission == .notDetermined {
                    RCNotice(.warning, explanation, action: "Allow") {
                        model.requestMicrophoneAccess()
                    }
                } else if model.micPermission.offersSystemSettings,
                          let url = MicrophoneAccess.systemSettingsURL {
                    RCNotice(.warning, explanation, action: "Open Settings") {
                        NSWorkspace.shared.open(url)
                    }
                } else {
                    RCNotice(.warning, explanation)
                }
            }

            RCRow("Input") {
                Picker("Input", selection: Binding(
                    get: { model.microphoneUID ?? "" },
                    set: { model.microphoneUID = $0.isEmpty ? nil : $0 })) {
                    Text("Choose a microphone").tag("")
                    ForEach(model.deviceCatalog.inputDevices) { device in
                        Text("\(device.name) (\(device.inputChannels) ch)").tag(device.uid)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 260)
            }

            if let microphone = model.microphone, microphone.inputChannels > 1 {
                RCRow("Channel") {
                    Picker("Channel", selection: $model.microphoneChannel) {
                        ForEach(0..<microphone.inputChannels, id: \.self) { index in
                            Text("Channel \(index + 1)").tag(index)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                }
            }

            calibration
        }
    }

    @ViewBuilder
    private var calibration: some View {
        VStack(alignment: .leading, spacing: 4) {
            RCRow("Calibration") {
                if let name = model.calibrationName {
                    Text(name).lineLimit(2).truncationMode(.middle).help(name)
                    Button {
                        model.clearCalibration()
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this file, to use another or none")
                    .accessibilityLabel("Remove calibration file")
                } else {
                    Button("Choose File...") { chooseCalibration() }
                    Text("Optional").foregroundStyle(Color.rcSecondary)
                    RCInfo("Without a calibration file the measured tonal balance is only as "
                           + "accurate as the microphone. Relative low-frequency correction is "
                           + "still useful.")
                }
            }
            if let calibration = model.calibration {
                // Under the file it describes, in the same column.
                VStack(alignment: .leading, spacing: 4) {
                    RCNote(String(format: "%d points, %.0f Hz to %.0f Hz.",
                                  calibration.pointCount, calibration.minHz, calibration.maxHz)
                           + (calibration.covers(minHz: 20, maxHz: 20000) ? ""
                              : " Outside this range the last known value is held, so the "
                                + "correction is less certain at the extremes."))
                    ForEach(calibration.warnings, id: \.self) { RCNote($0) }
                }
                .padding(.leading, RCMetrics.label + 8)
            }
        }

        if let error = model.calibrationError { RCNotice(.warning, error) }
    }

    private func chooseCalibration() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = []
        panel.allowedFileTypes = ["txt", "cal", "csv"]
        panel.message = "Choose a microphone calibration file"
        if panel.runModal() == .OK, let url = panel.url {
            model.loadCalibration(from: url)
        }
    }

    // MARK: - Channels

    private var channelsCard: some View {
        let plan = model.plan
        let count = model.mode == .inputChannels ? model.vm.numMatrixInputs
                                                 : model.vm.numOutputChannels
        let available = (0..<count).filter { plan.target(at: $0) != nil }
        let unavailable = (0..<count).filter { plan.target(at: $0) == nil }

        return RCCard(title: "Channels to correct") {
            RCInfo(model.mode.summary)
            Picker("Correct", selection: $model.mode) {
                ForEach(MeasurementMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .onChange(of: model.mode) { _, _ in model.modeChanged() }
            .disabled(isLocked)
        } content: {
            if isLocked {
                RCNotice(.info, "To change the mode, the speaker types or the crossovers, "
                         + "discard the measurements.", action: "Start Again") {
                    model.startAgain()
                }
                .disabled(run.isRunning)
            }
            if !available.isEmpty {
                VStack(spacing: 0) {
                    ChannelRowHeading(hasCrossovers: !model.crossoverDisclosures.isEmpty,
                                      hasChoice: model.crossoverDisclosures.contains {
                                          !model.isProtected($0.outputIndex)
                                      },
                                      hasIdentify: model.mode == .outputChannels)
                    ForEach(available, id: \.self) { index in
                        RCDivider()
                        channelRow(index, target: plan.target(at: index))
                    }
                }
            }

            if !unavailable.isEmpty {
                RCDisclosure(title: "Not available", detail: "\(unavailable.count)",
                             isExpanded: $showsUnavailable) {
                    ForEach(unavailable, id: \.self) { index in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(model.targetName(index))
                                .foregroundStyle(Color.rcSecondary)
                                .lineLimit(1)
                                .frame(width: 140, alignment: .leading)
                            RCNote(plan.obstacle(at: index)?
                                .describe(outputName: model.speakerName,
                                          inputName: model.inputName) ?? "")
                            Spacer(minLength: 0)
                        }
                        .font(.rcBody)
                    }
                }
            }

            ForEach(Array(plan.warnings.enumerated()), id: \.offset) { _, warning in
                RCNotice(.info, warning.describe(outputName: model.speakerName,
                                                 inputName: model.inputName))
            }

            if !model.selectedSubwoofers.isEmpty {
                RCNotice(.info, "If the subwoofer has its own low-pass filter, turn it off or up "
                         + "as far as it goes. Set its volume a little louder than you want, "
                         + "since it is turned down to match the speakers. Then leave it alone "
                         + "until you have finished.")
            }

            RCNote("Applying the result replaces all ten PEQ bands on each "
                   + (model.mode == .inputChannels ? "input" : "output")
                   + " you correct. Until then your own bands are put back after measuring."
                   + (model.mode == .inputChannels ? " Crossovers are never touched." : ""))
        }
    }

    private func channelRow(_ index: Int, target: MeasurementTarget?) -> some View {
        let isDisabled = target == nil || !model.isDeviceConnected
        let isSelected = model.selectedTargets.contains(index)
        let disclosure = isSelected
            ? model.crossoverDisclosures.first { $0.outputIndex == index } : nil
        return VStack(alignment: .leading, spacing: 6) {
            ChannelRowLayout {
                Toggle(isOn: Binding(
                    get: { model.selectedTargets.contains(index) },
                    set: { isOn in
                        if isOn { model.selectedTargets.insert(index) }
                        else { model.selectedTargets.remove(index) }
                        model.targetsChanged()
                    })) {
                    RCChannelName(name: model.targetName(index), colour: model.channelColor(index),
                                  isActive: isSelected)
                        .padding(.leading, 4)
                }
                .disabled(isDisabled)
            } kind: {
                Picker("Type", selection: kindBinding(index)) {
                    ForEach(OutputKind.allCases.filter {
                        $0 != .driver || model.mode == .outputChannels
                    }, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .disabled(isDisabled || isLocked)
            } detail: {
                if let disclosure {
                    crossover(disclosure)
                } else if let target, model.mode == .inputChannels,
                          target.excitedOutputs.count > 1 {
                    // Naming the drivers makes bass management visible rather
                    // than something the user has to infer.
                    let outputs = target.excitedOutputs.map(model.speakerName)
                        .joined(separator: ", ")
                    Text("Plays through \(outputs)")
                        .font(.rcCaption)
                        .foregroundStyle(Color.rcSecondary)
                        .lineLimit(2)
                        .help(outputs)
                }
            } action: {
                // Mapping a correction to the wrong channel is a silent
                // failure, and this is the cheap defence against it.
                if model.mode == .outputChannels {
                    Button("Identify") { model.vm.identifyOutput(index) }
                        .disabled(isDisabled)
                        .help("Play a sound through this output")
                        .frame(width: ChannelRowColumns.identify, alignment: .leading)
                }
            }

            if let disclosure, let caution = bypassCaution(disclosure) {
                // Under the channel's name, clear of its tick box.
                RCNote(caution).padding(.leading, 34).padding(.bottom, 4)
            }
            if isSelected, model.unsafeOutputs.contains(index) {
                RCNotice(.error, model.unsafeExplanation(index))
            }
        }
        .font(.rcBody)
        .padding(.vertical, 4)
        .frame(minHeight: RCMetrics.row)
    }

    /// What happens to this output's crossover during the sweeps.
    ///
    /// Off is the default: the speaker is then corrected as it is, and the
    /// crossover goes on top with an effect that is known exactly. One that
    /// protects a tweeter or midrange driver stays on and offers no choice.
    private func crossover(_ disclosure: CrossoverDisclosure) -> some View {
        let output = disclosure.outputIndex
        let isKept = model.keepCrossoverOutputs.contains(output)
        let isProtected = model.isProtected(output)
        return HStack(spacing: 10) {
            Text(disclosure.description)
                .foregroundStyle(Color.rcSecondary)
                .lineLimit(2)
                .help(disclosure.description)
                .frame(width: 156, alignment: .leading)
            if isProtected {
                Label("Stays on to protect this driver", systemImage: "lock.fill")
                    .font(.rcCaption)
                    .foregroundStyle(Color.rcSecondary)
                    .lineLimit(1)
            } else {
                Picker("Crossover while measuring", selection: Binding(
                    get: { isKept },
                    set: { keep in
                        if keep { model.keepCrossoverOutputs.insert(output) }
                        else { model.keepCrossoverOutputs.remove(output) }
                    })) {
                    Text("Off while measuring").tag(false)
                    Text("Keep on").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .disabled(isLocked)
            }
        }
    }

    private func bypassCaution(_ disclosure: CrossoverDisclosure) -> String? {
        let output = disclosure.outputIndex
        guard !model.isProtected(output), !model.keepCrossoverOutputs.contains(output) else {
            return nil
        }
        return disclosure.bypassCaution(sweepStartHz: model.sweepStart(
            output, default: model.targetRoles[output] == .subwoofer ? 5 : 10))
    }

    /// What an output feeds, in the terms a user would answer in.
    private enum OutputKind: CaseIterable {
        case fullRange, bassLimited, subwoofer, driver

        var title: String {
            switch self {
            case .fullRange: return "Full range"
            case .bassLimited: return "Bass limited"
            case .subwoofer: return "Subwoofer"
            case .driver: return "Tweeter or midrange"
            }
        }
    }

    private func kindBinding(_ index: Int) -> Binding<OutputKind> {
        Binding(
            get: {
                if model.driverOutputs.contains(index) { return .driver }
                switch model.targetRoles[index] ?? .fullRange {
                case .fullRange: return .fullRange
                case .bassLimited: return .bassLimited
                case .subwoofer: return .subwoofer
                }
            },
            set: { kind in
                if kind == .driver { model.driverOutputs.insert(index) }
                else { model.driverOutputs.remove(index) }
                switch kind {
                case .fullRange: model.targetRoles[index] = .fullRange
                case .bassLimited, .driver: model.targetRoles[index] = .bassLimited
                case .subwoofer: model.targetRoles[index] = .subwoofer
                }
            })
    }

    // MARK: - Positions

    private var positionsCard: some View {
        RCCard("Microphone positions") {
            Picker("Positions", selection: $model.plannedPositions) {
                Text("3 Quick").tag(3)
                Text("5 Recommended").tag(5)
                Text("9 Wide").tag(9)
                Text("13 Thorough").tag(13)
                Text("21 Maximum").tag(21)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            RCNote("More positions make the result hold over a wider area. You can stop after "
                   + "any of them.")
        }
    }
}

/// The columns of a channel's row: what it is, what it feeds, its crossover,
/// and a way to hear it. The crossover drops to a line of its own, under the
/// type, where the window is too narrow for all four.
private struct ChannelRowLayout<Name: View, Kind: View, Detail: View, Action: View>: View {
    @ViewBuilder let name: () -> Name
    @ViewBuilder let kind: () -> Kind
    @ViewBuilder let detail: () -> Detail
    @ViewBuilder let action: () -> Action
    @Environment(\.rcContentWidth) private var width

    var body: some View {
        let fits = width >= ChannelRowColumns.fitsFrom
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: ChannelRowColumns.gap) {
                name().frame(width: ChannelRowColumns.name, alignment: .leading)
                kind().frame(width: ChannelRowColumns.kind, alignment: .leading)
                action()
                if fits { detail() }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 22)
            if !fits {
                detail().padding(.leading, ChannelRowColumns.name + ChannelRowColumns.gap)
            }
        }
    }
}

private enum ChannelRowColumns {
    static let name: CGFloat = 140
    static let kind: CGFloat = 130
    static let gap: CGFloat = 12
    static let identify: CGFloat = 60
    static let fitsFrom: CGFloat = 820
}

private struct ChannelRowHeading: View {
    let hasCrossovers: Bool
    /// Whether any of them can be switched off for the sweeps.
    let hasChoice: Bool
    let hasIdentify: Bool
    @Environment(\.rcContentWidth) private var width

    var body: some View {
        let fits = width >= ChannelRowColumns.fitsFrom
        HStack(spacing: ChannelRowColumns.gap) {
            Text("Channel").frame(width: ChannelRowColumns.name, alignment: .leading)
            HStack(spacing: 0) {
                Text(hasCrossovers && !fits ? "Type and crossover" : "Type")
                if hasChoice, !fits { explanation }
            }
            .frame(width: ChannelRowColumns.kind, alignment: .leading)
            if hasIdentify { Color.clear.frame(width: ChannelRowColumns.identify, height: 1) }
            if hasCrossovers, fits {
                HStack(spacing: 0) {
                    Text("Crossover")
                    if hasChoice { explanation }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(height: 14)
        .font(.rcColumn)
        .foregroundStyle(Color.rcSecondary)
        .padding(.bottom, 5)
    }

    /// Once for the column, not on every row of it.
    private var explanation: some View {
        RCInfo("Switched off while measuring, so each speaker is corrected over everything it "
               + "can play. It is put back afterwards, and you choose the crossover once the "
               + "speaker's range is known.")
    }
}
