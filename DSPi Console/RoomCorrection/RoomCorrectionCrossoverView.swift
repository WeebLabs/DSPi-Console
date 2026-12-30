import SwiftUI

/// Where the speakers hand the bass to the subwoofer.
///
/// Sits between measuring and calculating because it needs the first and
/// decides the second: the frequency comes from what each speaker was found to
/// play, and each one is then only corrected over what it will be asked for.
struct RoomCorrectionCrossoverView: View {
    @ObservedObject var model: RoomCorrectionModel

    /// The frequency to go back to when switching between the two choices.
    private var frequency: Double {
        if case .set(let hz) = model.plannedCrossover { return hz }
        return model.crossoverSuggestion?.hz ?? 80
    }

    private var isSetting: Bool {
        if case .set = model.plannedCrossover { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    choiceSection
                    Divider()
                    outputsSection
                }
                .padding(22)
            }
            Divider()
            footer
        }
    }

    // MARK: - Choosing

    private var choiceSection: some View {
        formSection("CROSSOVER") {
            note("The speakers were measured without their crossovers. Choose what they "
                 + "play through from here on, and each one is corrected only over the "
                 + "range it will play. Nothing changes on the device until you apply.")

            if model.crossoverOutputs.isEmpty {
                note(model.selectedSubwoofers.isEmpty
                     ? "No subwoofer is selected, so there is nothing to hand the bass "
                       + "over to. Every output keeps the crossover it has."
                     : "None of the selected speakers shares an input with a subwoofer in "
                       + "the matrix mixer, so taking the bass off them would lose it. "
                       + "Every output keeps the crossover it has.")
            } else {
                Picker("", selection: Binding(
                    get: { isSetting },
                    set: { model.setCrossover($0 ? .set(hz: frequency) : .keep) })) {
                    Text("Keep what I have").tag(false)
                    Text("Set one frequency").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 320)

                if isSetting { frequencyControls }
                suggestionNotes
            }
        }
    }

    private var frequencyControls: some View {
        HStack(spacing: 10) {
            Text("Frequency")
                .frame(width: 130, alignment: .leading)
            Slider(value: Binding(
                get: { frequency },
                set: { model.setCrossover(.set(hz: $0)) }), in: 40...200, step: 5)
                .frame(width: 240)
            Text(String(format: "%.0f Hz", frequency))
                .font(.system(size: 11, design: .monospaced))
                .frame(width: 60, alignment: .trailing)
            if let suggested = model.crossoverSuggestion?.hz, suggested != frequency {
                Button(String(format: "Use %.0f Hz", suggested)) {
                    model.setCrossover(.set(hz: suggested))
                }
                .controlSize(.small)
            }
            Spacer()
        }
        .font(.system(size: 12))
    }

    @ViewBuilder
    private var suggestionNotes: some View {
        if let suggestion = model.crossoverSuggestion {
            note(String(format: "Suggested: %.0f Hz. Your speakers play well down to about "
                        + "%.0f Hz and the subwoofer up to about %.0f Hz.",
                        suggestion.hz, suggestion.speakersReachHz,
                        suggestion.subwoofersReachHz))
            if suggestion.leavesAGap {
                warning("The speakers and the subwoofer barely overlap, so there may be a "
                        + "dip where they meet. If the subwoofer has its own low-pass "
                        + "filter, turn it off or up as far as it goes, then measure again.")
            }
            if isSetting, frequency < suggestion.speakersReachHz {
                warning(String(format: "At %.0f Hz the speakers are still being asked for "
                               + "bass they do not play well.", frequency))
            }
        } else {
            note("Measure at least one position to get a suggestion.")
        }
    }

    // MARK: - Outputs

    private var outputsSection: some View {
        formSection("EACH OUTPUT") {
            HStack(spacing: 0) {
                Text("OUTPUT").frame(width: 130, alignment: .leading)
                Text("NOW").frame(width: 230, alignment: .leading)
                Text("AFTER APPLYING").frame(width: 230, alignment: .leading)
                Spacer()
            }
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.secondary)

            ForEach(model.selectedTargets.sorted(), id: \.self) { output in
                HStack(spacing: 0) {
                    Text(model.speakerName(output))
                        .frame(width: 130, alignment: .leading)
                    Text(describe(output, model.liveCrossover(output)))
                        .foregroundStyle(.secondary)
                        .frame(width: 230, alignment: .leading)
                    Text(describe(output, model.plannedCrossoverBank(output)))
                        .frame(width: 230, alignment: .leading)
                    Spacer()
                }
                .font(.system(size: 11))
            }
        }
    }

    private func describe(_ output: Int, _ bands: [FilterParams]) -> String {
        CrossoverDisclosure.read(outputIndex: output, bands: bands)?.description ?? "None"
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            Button("Back") { model.step = .measurements }
            Spacer()
            Button("Continue to Target") { model.step = .target }
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }

    // MARK: - Helpers

    private func formSection<Content: View>(_ title: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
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
