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
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    microphoneSection
                    Divider()
                    levelsSection
                }
                .padding(22)
            }
            Divider()
            footer
        }
        .onDisappear {
            // Leaving must not leave the device rewired, or still playing.
            if run.isRunning { run.cancel() }
        }
    }

    // MARK: - Microphone

    private var microphoneSection: some View {
        formSection("MICROPHONE") {
            Text(model.microphone?.name ?? "No microphone selected")
                .font(.system(size: 12, weight: .medium))
            note("Put the microphone where you normally sit, pointing at the ceiling "
                 + "if it is an omnidirectional measurement microphone such as a UMIK-1.")

            // Only when it could not be held: a gain someone can still move is
            // theirs to leave alone.
            if let outcome = check.microphoneGainOutcome, !outcome.isPinned {
                warning(outcome.explanation)
            }
        }
    }

    // MARK: - Levels

    private var levelsSection: some View {
        formSection("LEVELS") {
            note("Short, quiet sweeps play through each channel in turn, no louder than "
                 + "the room needs. Set the volume to where you usually listen first.")

            VStack(alignment: .leading, spacing: 7) {
                ForEach(speakers, id: \.self) { speaker in
                    row(speaker)
                }
            }
            .padding(.vertical, 4)

            HStack(spacing: 12) {
                if run.isRunning {
                    Button("Stop") { run.cancel() }
                } else {
                    Button(hasFindings ? "Check Again" : "Check Levels") {
                        run.checkLevels(model: model)
                    }
                    .keyboardShortcut(isDone ? nil : .defaultAction)
                    .disabled(!run.canCapture(model: model))
                }
                Spacer()
            }

            if !run.isRunning {
                ForEach(model.unsafeSweeps + [run.errorMessage].compactMap { $0 }
                            + model.levelProblems(), id: \.self) { warning($0) }
            }
        }
    }

    private func row(_ speaker: Int) -> some View {
        HStack(spacing: 10) {
            Text(model.targetName(speaker))
                .font(.system(size: 12))
                .lineLimit(1)
                .frame(width: 130, alignment: .leading)
            Group {
                if check.checking == speaker {
                    ProgressView().controlSize(.small)
                } else if let finding = check.findings[speaker] {
                    Image(systemName: finding.problem == nil ? "checkmark.circle.fill"
                                                             : "exclamationmark.triangle.fill")
                        .foregroundStyle(finding.problem == nil ? Color.green : Color.orange)
                } else {
                    Image(systemName: "circle").foregroundStyle(.tertiary)
                }
            }
            .frame(width: 20, height: 16)
            Text(status(speaker))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 130, alignment: .leading)
            Text(detail(speaker))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 120, alignment: .leading)
            Spacer()
        }
    }

    private func status(_ speaker: Int) -> String {
        if check.checking == speaker { return "Listening" }
        guard let finding = check.findings[speaker] else { return "Not checked" }
        switch finding.problem {
        case nil: return "Ready"
        case .notHeard: return "Not heard"
        case .tooLoud: return "Too loud"
        case .noisy(let hz, _): return hz <= 200 ? "Ready, noisy bass" : "Too noisy"
        }
    }

    private func detail(_ speaker: Int) -> String {
        guard check.checking != speaker, let finding = check.findings[speaker],
              finding.problem?.blocksMeasuring != true else { return "" }
        return String(format: "%.0f dBFS, %.0f s", finding.setting.levelDbfs,
                      finding.setting.seconds)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button("Back") { model.step = .setup }
                .disabled(run.isRunning)
            Spacer()
            Button("Continue to Measurements") { model.step = .measurements }
                .keyboardShortcut(isDone ? .defaultAction : nil)
                .disabled(run.isRunning || !isDone)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }

    // MARK: - Helpers

    private var speakers: [Int] { model.selectedTargets.sorted() }

    private var hasFindings: Bool { speakers.contains { check.findings[$0] != nil } }

    /// Every channel has a level that can be measured with.
    private var isDone: Bool {
        !speakers.isEmpty && speakers.allSatisfy {
            check.findings[$0].map { $0.problem?.blocksMeasuring != true } ?? false
        }
    }

    private func formSection<Content: View>(_ title: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 11))
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}
