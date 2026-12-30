import SwiftUI

/// The step that finds out how loud each channel has to play.
///
/// One button. Everything the app can settle by itself it settles without
/// saying so, and what is left on the screen afterwards needs the user: an
/// amplifier that is off, a volume control, a noisy room.
struct RoomCorrectionLevelCheckView: View {
    @ObservedObject var model: RoomCorrectionModel
    @ObservedObject private var check: LevelCheckController
    @ObservedObject private var run: MeasurementRun

    init(model: RoomCorrectionModel) {
        self.model = model
        self.check = model.levelCheck
        self.run = model.run
    }

    var body: some View {
        RCPage(title: "Level Check",
               subtitle: "Short, quiet sweeps find how loud each channel has to play.") {
            // The table needs its fixed columns and a bar worth reading.
            RCColumns(leadingWidth: 290, pairsFrom: 760) {
                beforeCard
            } trailing: {
                levelsCard
            }
        } bar: {
            Button("Back") { model.step = .setup }
                .disabled(run.isRunning)
            Spacer()
            Button("Continue to Measurements") { model.step = .measurements }
                .rcProminent(isDone)
                .keyboardShortcut(isDone ? .defaultAction : nil)
                .disabled(run.isRunning || !isDone)
        }
        .onDisappear {
            // Leaving must not leave the device rewired, or still playing.
            if run.isRunning { run.cancel() }
        }
    }

    // MARK: - What to do first

    private var beforeCard: some View {
        RCCard("Before you start") {
            step("mic", "Place the microphone",
                 "Where you normally sit. Point it at the ceiling if it is an omnidirectional "
                 + "measurement microphone such as a UMIK-1.")
            step("speaker.wave.2", "Set the volume",
                 "To where you usually listen, then leave it alone.")

            // Only when it could not be held: a gain someone can still move is
            // theirs to leave alone.
            if let outcome = check.microphoneGainOutcome, !outcome.isPinned {
                RCNotice(.warning, outcome.explanation)
            }

            Group {
                if run.isRunning {
                    Button("Stop") { run.cancel() }
                } else {
                    Button(hasFindings ? "Check Again" : "Check Levels") {
                        run.checkLevels(model: model)
                    }
                    .rcProminent(!isDone)
                    .keyboardShortcut(isDone ? nil : .defaultAction)
                    .disabled(!run.canCapture(model: model) || !model.canContinue)
                }
            }
            .controlSize(.regular)
            // Under the words rather than the symbols.
            .padding(.leading, 30)

            if !run.isRunning { RCSetupBlocker(model: model) }
        }
    }

    private func step(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(Color.rcSecondary)
                .frame(width: 20, height: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.rcPrimary)
                RCNote(detail)
            }
        }
    }

    // MARK: - Levels

    private var levelsCard: some View {
        RCCard(title: "Sweep levels") {
            Text(model.microphone?.name ?? "No microphone selected")
                .font(.rcCaption)
                .foregroundStyle(Color.rcSecondary)
                .lineLimit(1)
        } content: {
            if !speakers.isEmpty {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Text("Channel").frame(width: 110, alignment: .leading)
                        Text("Sweep level").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Length").frame(width: 44, alignment: .trailing)
                        Text("Status").frame(width: 100, alignment: .leading)
                            .padding(.leading, 8)
                    }
                    .font(.rcColumn)
                    .foregroundStyle(Color.rcSecondary)
                    .padding(.bottom, 5)
                    ForEach(speakers, id: \.self) { speaker in
                        RCDivider()
                        row(speaker)
                    }
                }
            }
            if speakers.isEmpty { RCNote("No channels are selected. Choose some in Setup.") }

            if !run.isRunning {
                ForEach([run.errorMessage].compactMap { $0 }
                            + model.levelProblems(), id: \.self) { RCNotice(.warning, $0) }
            }
        }
    }

    private func row(_ speaker: Int) -> some View {
        HStack(spacing: 12) {
            RCChannelName(name: model.targetName(speaker), colour: model.channelColor(speaker))
                .frame(width: 110, alignment: .leading)
            LevelBar(levelDbfs: usableSetting(speaker)?.levelDbfs,
                     colour: model.channelColor(speaker))
                .frame(minWidth: 40)
            Text(usableSetting(speaker).map { String(format: "%.0f dBFS", $0.levelDbfs) } ?? "")
                .font(.rcValue)
                .foregroundStyle(Color.rcPrimary)
                .frame(width: 62, alignment: .trailing)
            Text(usableSetting(speaker).map { String(format: "%.0f s", $0.seconds) } ?? "")
                .font(.rcValue)
                .foregroundStyle(Color.rcSecondary)
                .frame(width: 44, alignment: .trailing)
            HStack(spacing: 6) {
                mark(speaker).frame(width: 16, height: 16)
                Text(status(speaker))
                    .foregroundStyle(Color.rcSecondary)
                    .lineLimit(1)
            }
            .frame(width: 100, alignment: .leading)
            .padding(.leading, 8)
        }
        .font(.rcBody)
        .frame(height: RCMetrics.row)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func mark(_ speaker: Int) -> some View {
        if check.checking == speaker {
            ProgressView().controlSize(.small)
        } else if let finding = check.findings[speaker] {
            Image(systemName: finding.problem == nil ? "checkmark.circle.fill"
                                                     : "exclamationmark.triangle.fill")
                .foregroundStyle(finding.problem == nil ? Color.green : Color.orange)
        } else {
            Image(systemName: "circle").foregroundStyle(Color.rcTertiary)
        }
    }

    private func usableSetting(_ speaker: Int) -> SweepSetting? {
        guard check.checking != speaker, let finding = check.findings[speaker],
              finding.problem?.blocksMeasuring != true else { return nil }
        return finding.setting
    }

    private func status(_ speaker: Int) -> String {
        if check.checking == speaker { return "Listening" }
        guard let finding = check.findings[speaker] else { return "Not checked" }
        switch finding.problem {
        case nil: return "Ready"
        case .notHeard: return "Not heard"
        case .tooLoud: return "Too loud"
        case .noisy(let hz, _): return hz <= 200 ? "Noisy bass" : "Too noisy"
        }
    }

    private var speakers: [Int] { model.selectedTargets.sorted() }

    private var hasFindings: Bool { speakers.contains { check.findings[$0] != nil } }

    /// Every channel has a level that can be measured with.
    private var isDone: Bool {
        !speakers.isEmpty && speakers.allSatisfy {
            check.findings[$0].map { $0.problem?.blocksMeasuring != true } ?? false
        }
    }
}

/// How loud a sweep plays, on a scale up to digital full scale.
private struct LevelBar: View {
    let levelDbfs: Double?
    let colour: Color

    private static let floorDb = -60.0

    var body: some View {
        GeometryReader { geometry in
            let fraction = levelDbfs.map { min(max(1 - $0 / Self.floorDb, 0), 1) } ?? 0
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.08))
                RoundedRectangle(cornerRadius: 3)
                    .fill(colour)
                    .frame(width: geometry.size.width * fraction)
                    .animation(.easeOut(duration: 0.25), value: fraction)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

extension View {
    /// Filled while this is the thing to do next, plain otherwise, so a step
    /// never shows two filled buttons.
    @ViewBuilder
    func rcProminent(_ isProminent: Bool) -> some View {
        if isProminent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
    }
}
