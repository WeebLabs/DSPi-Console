import Foundation

/// One channel's verification sweep, measured with the correction live.
struct VerificationResult: Identifiable, Equatable {
    let speakerIndex: Int
    /// Measured with the filters active, referenced to the prediction so the
    /// two can be compared on shape rather than on absolute level.
    let measuredDb: [Double]
    let predictedDb: [Double]
    let targetDb: [Double]
    /// Worst absolute difference between measured and predicted, over the
    /// corrected band.
    let worstDeviationDb: Double
    /// Root mean square of the same difference, which is the fairer summary.
    let rmsDeviationDb: Double
    /// How much louder the channel measured than predicted, over the band its
    /// level was matched in. A shift every channel shares means nothing: only
    /// the differences between channels do.
    let levelErrorDb: Double

    var id: Int { speakerIndex }

    /// A verification is about whether the model held, not about whether the
    /// room is good. Anything under about 3 dB RMS means the filters are doing
    /// what was predicted; beyond that something is wrong with the path rather
    /// than with the correction.
    var agreesWithPrediction: Bool { rmsDeviationDb <= 3.0 }

    var summary: String {
        agreesWithPrediction
            ? String(format: "Measured response matches the prediction to %.1f dB RMS.",
                     rmsDeviationDb)
            : String(format: "Measured response differs from the prediction by %.1f dB "
                     + "RMS. Check the routing and that the correct speaker is playing.",
                     rmsDeviationDb)
    }
}

/// Whether the channels came out at the levels they were matched to.
///
/// Each is compared with its own prediction at the same microphone position,
/// and then with the others. Whatever every channel shares - the volume, the
/// microphone's gain, the temperature - drops out, and so does what makes a
/// subwoofer or a crossed-over speaker read differently from a full-range one,
/// since the prediction includes it.
struct LevelAgreement: Equatable {

    struct Deviation: Identifiable, Equatable {
        let speakerIndex: Int
        let deviationDb: Double
        var id: Int { speakerIndex }
    }

    /// Each channel against the median, for naming the outlier and for the
    /// residual offsets.
    let deviations: [Deviation]
    /// The spread between the loudest and quietest channel.
    ///
    /// The headline figure, because the spec's tolerance is on the
    /// channel-to-channel difference. Deviation from the median would halve it:
    /// two channels 1 dB apart each sit 0.5 dB from their own median and would
    /// pass a 0.5 dB test while being audibly unbalanced against each other.
    let worstDeviationDb: Double

    static let passWithinDb = 0.5
    /// Above this a residual pass would be chasing something physical rather
    /// than converging.
    static let retryableBelowDb = 2.0

    var passes: Bool { deviations.count < 2 || worstDeviationDb <= Self.passWithinDb }
    var isRetryable: Bool { !passes && worstDeviationDb < Self.retryableBelowDb }

    init(results: [VerificationResult]) {
        guard results.count >= 2 else {
            deviations = results.map { .init(speakerIndex: $0.speakerIndex,
                                                deviationDb: 0) }
            worstDeviationDb = 0
            return
        }

        // Against the median, so one stray channel is reported as the outlier
        // rather than shifting the reference and implicating every other one.
        let sorted = results.map(\.levelErrorDb).sorted()
        let median = sorted.count % 2 == 1
            ? sorted[sorted.count / 2]
            : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2

        deviations = results
            .map { .init(speakerIndex: $0.speakerIndex,
                         deviationDb: $0.levelErrorDb - median) }
            .sorted { $0.speakerIndex < $1.speakerIndex }
        worstDeviationDb = (sorted.last ?? 0) - (sorted.first ?? 0)
    }

    /// The offset that would bring each channel the rest of the way.
    ///
    /// Only meaningful once, and only when the residual is small: a larger one
    /// means something physical changed and applying it would chase noise.
    var residualOffsets: [Int: Double] {
        guard isRetryable else { return [:] }
        return Dictionary(uniqueKeysWithValues:
            deviations.map { ($0.speakerIndex, -$0.deviationDb) })
    }

    var summary: String {
        if deviations.count < 2 {
            return "Only one channel was measured, so there is no level agreement to "
                 + "report."
        }
        if passes {
            return String(format: "Channels agree to %.2f dB, within the %.1f dB "
                          + "tolerance.", worstDeviationDb, Self.passWithinDb)
        }
        if isRetryable {
            return String(format: "Channels differ by up to %.2f dB. One more small "
                          + "adjustment should close it.", worstDeviationDb)
        }
        return String(format: "Channels differ by up to %.2f dB, which is more than a "
                      + "residual adjustment should be asked to fix. Check that nothing "
                      + "moved, that the microphone is back at the first position, and "
                      + "that each sweep played through the speaker it was "
                      + "meant to.", worstDeviationDb)
    }
}

/// Runs the verification sweeps after a successful apply.
///
/// Spec section 5: "It repeats a sweep at the main position with the new
/// filters active and overlays measured-after, predicted-after, and target."
/// This is the strongest check available for a routing mistake, a gain change
/// or a poor model, and it is the specific capability that device-side
/// generation could never have provided.
@MainActor
final class CorrectionVerifier: ObservableObject {

    enum State: Equatable {
        case idle
        case sweeping(speaker: Int, done: Int, of: Int)
        case finished
        case failed(String)

        var isBusy: Bool { if case .sweeping = self { return true }; return false }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var results: [VerificationResult] = []
    /// Whether the channels came out level with each other.
    @Published private(set) var levelAgreement: LevelAgreement?

    private let session: MeasurementSession
    private let design: CorrectionDesign

    init(session: MeasurementSession, design: CorrectionDesign) {
        self.session = session
        self.design = design
    }

    /// Sweeps each applied channel once, at the main listening position.
    ///
    /// One position, not the whole set: this confirms the write took and the
    /// path is what was assumed. Repeating the whole campaign would be a second
    /// measurement, and the correction is not recalculated from it.
    func verify(plans: [ChannelApplyPlan],
                model: RoomCorrectionModel) async {
        guard !state.isBusy else { return }
        guard let microphone = model.microphone,
              let playbackDevice = model.playbackDevice else {
            state = .failed("The microphone or the DSPi is no longer available.")
            return
        }
        guard !plans.isEmpty else {
            state = .failed("Nothing was applied, so there is nothing to verify.")
            return
        }

        results = []
        levelAgreement = nil
        var collected: [VerificationResult] = []
        // A gain that moved before this started is common to every channel and
        // drops out. One that moves partway through does not.
        let chain = model.levelCheck.chainGuard
        let wasSteady = chain.recheck(currentUID: microphone.uid) == nil

        // Busy from here, so that it can be stopped while the device is prepared.
        state = .sweeping(speaker: plans[0].speakerIndex, done: 0, of: plans.count)
        do {
            // Nothing is flattened: the filters being live is the point.
            try await session.begin(mode: model.mode, correctedChannels: [])

            for (index, plan) in plans.enumerated() {
                state = .sweeping(speaker: plan.speakerIndex, done: index, of: plans.count)

                let speaker = plan.speakerIndex
                let sweepPlan = try verificationPlan(for: speaker, model: model)
                try await session.remeasure(speaker: sweepPlan,
                                            inPosition: verificationPosition(),
                                            microphone: microphone,
                                            microphoneChannel: model.microphoneChannel,
                                            playbackDevice: playbackDevice,
                                            calibration: model.calibration)

                guard let measured = session.positions.last?.measurements
                    .first(where: { $0.speakerIndex == speaker }),
                      measured.verdict.isUsable else {
                    await finish(.failed("The verification sweep of "
                                         + "\(model.targetName(speaker)) was not usable."))
                    return
                }

                collected.append(compare(plan: plan, measured: measured.magnitudesDb))
            }

            if wasSteady, let violation = chain.check(currentUID: microphone.uid) {
                await finish(.failed(violation.explanation
                                     + " Put it back and verify again."))
                return
            }

            results = collected
            levelAgreement = LevelAgreement(results: collected)
            await finish(.finished)
        } catch {
            await finish(.failed(error.localizedDescription))
        }
    }

    // MARK: - Internals

    /// A sweep that isolates the channel but leaves the correction running.
    private func verificationPlan(for speaker: Int,
                                  model: RoomCorrectionModel) throws -> MeasurementSession.SpeakerPlan {
        let role = model.targetRoles[speaker] ?? .fullRange
        let sweep = try model.sweep(for: speaker, role: role)

        switch model.mode {
        case .inputChannels:
            return MeasurementSession.SpeakerPlan(speakerIndex: speaker,
                                                  playbackChannel: speaker,
                                                  sweep: sweep,
                                                  role: role)
        case .outputChannels:
            let path = model.routing.verificationPath(forOutput: speaker)
            // The prediction starts from a measurement without the crossover, so
            // its effect comes off here too. The planned gain stays in: it is
            // part of what is being checked.
            let crossover = CrossoverPlan.responseDb(model.liveCrossover(speaker),
                                                     frequencies: session.grid.frequencies)
            let drive = Double(model.livePreamp(path.driveInput))
            return MeasurementSession.SpeakerPlan(speakerIndex: speaker,
                                                  playbackChannel: path.driveInput,
                                                  sweep: sweep,
                                                  role: role,
                                                  forcedPath: path,
                                                  compensationDb: crossover.map { $0 + drive })
        }
    }

    /// Verification writes into a scratch position rather than the measurement
    /// set, so it can never be folded into the correction it is checking.
    private func verificationPosition() -> Int {
        if let existing = session.positions.firstIndex(where: { $0.name == Self.scratchName }) {
            return existing
        }
        session.stubPositions(session.positions + [
            .init(name: Self.scratchName, measurements: [], weight: 0, enabled: false)
        ])
        return session.positions.count - 1
    }

    private static let scratchName = "Verification"

    /// Taken away again afterwards, or the measurements list would offer it as
    /// a position to correct from.
    private func finish(_ outcome: State) async {
        await session.end()
        if let index = session.positions.firstIndex(where: { $0.name == Self.scratchName }) {
            session.removePosition(at: index)
        }
        state = outcome
    }

    private func compare(plan: ChannelApplyPlan,
                         measured: [Double]) -> VerificationResult {
        let speaker = plan.speakerIndex
        let predicted = predictedCurve(for: plan)
        let target = design.curve(.target, channel: speaker)
        let weight = design.curve(.maskWeight, channel: speaker)

        guard measured.count == predicted.count, !measured.isEmpty else {
            return VerificationResult(speakerIndex: speaker,
                                      measuredDb: measured,
                                      predictedDb: predicted,
                                      targetDb: target,
                                      worstDeviationDb: 0,
                                      rmsDeviationDb: 0,
                                      levelErrorDb: 0)
        }

        let frequencies = design.grid.frequencies
        let shape = design.previewTargetCurve()
        func level(_ curve: [Double]) -> Double {
            ChannelLevels.level(curve, relativeTo: shape.isEmpty ? nil : shape,
                                frequencies: frequencies, band: plan.levelBandHz)
        }

        // Weighted by the correction mask and kept to the corrected range, so
        // neither the speaker's roll-off nor what the crossover removes counts
        // as a failure to match or shifts the reference.
        let corrected = design.correctedRanges[speaker] ?? 10...24000
        let weights = measured.indices.map { index -> Double in
            guard corrected.contains(frequencies[index]) else { return 0 }
            let value = weight.indices.contains(index) ? weight[index] : 1
            return value > 0.01 ? value : 0
        }
        let total = weights.reduce(0, +)
        func mean(_ curve: [Double]) -> Double {
            total > 0 ? zip(curve, weights).map(*).reduce(0, +) / total : 0
        }

        // The shape comparison is about whether the filters did what was
        // modelled, so the difference in level is taken out of it first.
        let offset = mean(predicted) - mean(measured)
        let aligned = measured.map { $0 + offset }
        var worst = 0.0
        var sumSquares = 0.0
        for index in measured.indices where weights[index] > 0 {
            let difference = aligned[index] - predicted[index]
            worst = max(worst, abs(difference))
            sumSquares += weights[index] * difference * difference
        }

        // Placed over the target for the plot, which is drawn at the level the
        // fit chose rather than at the one the gains produce.
        let drawn = Double(plan.compensatedGainDb) - plan.trimDb - plan.residualDb
        return VerificationResult(
            speakerIndex: speaker,
            measuredDb: aligned.map { $0 - drawn },
            predictedDb: predicted.map { $0 - drawn },
            targetDb: target,
            worstDeviationDb: worst,
            rmsDeviationDb: total > 0 ? sqrt(sumSquares / total) : 0,
            levelErrorDb: level(measured) - level(predicted))
    }

    /// What this sweep should show: the first position as it was measured, plus
    /// the filters and the gain that were written.
    ///
    /// The first position rather than the average of all of them, because that
    /// is where the microphone is put back. One position and the average differ
    /// by more in the bass than the tolerance being checked.
    private func predictedCurve(for plan: ChannelApplyPlan) -> [Double] {
        let speaker = plan.speakerIndex
        let first = session.positions
            .first { $0.enabled && $0.name != Self.scratchName }?.measurements
            .first { $0.speakerIndex == speaker && $0.verdict.isUsable }?.magnitudesDb
        let measured = first ?? design.curve(.powerAverage, channel: speaker)
        let correction = design.curve(.correction, channel: speaker)
        guard measured.count == correction.count else { return [] }
        // The bands carry the correction without its trim, and the gain has it.
        let gain = Double(plan.compensatedGainDb) - plan.trimDb - plan.residualDb
        return zip(measured, correction).map { $0 + $1 + gain }
    }
}
