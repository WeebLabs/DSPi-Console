import Combine
import Foundation

/// What has been written to the DSPi, and what measuring it afterwards showed.
///
/// Owned by the model rather than by the Apply step, like the capture run and
/// the level check: what the device is carrying does not change because
/// somebody looked at another step.
@MainActor
final class RoomCorrectionApplyRun: ObservableObject {

    /// Channels to write. Everything corrected, until the user picks.
    @Published var selected: Set<Int> = []
    @Published private(set) var state: CorrectionApplier.State = .idle
    @Published private(set) var verifyState: CorrectionVerifier.State = .idle
    @Published private(set) var results: [VerificationResult] = []
    @Published private(set) var levelAgreement: LevelAgreement?
    @Published private(set) var comparison: CorrectionComparison?
    /// Level nudge from verification, once applied. Folded into `plans`, so
    /// everything downstream sees one description of the device.
    @Published private(set) var residual: [Int: Double] = [:]
    /// What the device holds from here, or empty.
    @Published private(set) var written: [ChannelApplyPlan] = []

    /// The DSPi it was written to.
    private var writtenSerial: String?
    private var isStopping = false
    private var writing: AnyCancellable?
    private var comparing: AnyCancellable?
    private var offered: Set<Int> = []
    /// The last standing read from a device that nothing here was changing.
    private var settled: Standing = .notApplied

    var isBusy: Bool { state.isBusy || verifyState.isBusy }
    var isApplied: Bool { !written.isEmpty }
    var isBypassed: Bool { comparison?.isBypassed ?? false }
    private var isSwitching: Bool { comparison?.isSwitching ?? false }

    /// Matched over the selection: deselecting the quietest speaker should not
    /// leave the rest turned down on its behalf.
    func plans(_ model: RoomCorrectionModel) -> [ChannelApplyPlan] {
        model.applyPlans(for: model.design.fittedChannels.filter(selected.contains))
            .map { $0.nudged(by: residual[$0.speakerIndex] ?? 0) }
    }

    /// Where the correction stands. The one answer the step list and the page
    /// both go by, checked against what the device holds now: a preset can be
    /// reloaded, or another DSPi selected, without this window being involved.
    enum Standing {
        case notApplied
        /// That DSPi is not the one selected, or none is.
        case disconnected
        /// Its filters or gains are no longer the ones written.
        case replaced
        case bypassed
        /// Still there, but no longer what this session would write.
        case outOfDate
        case current

        /// Whether the DSPi is carrying it, playing or bypassed.
        var isOnDevice: Bool {
            switch self {
            case .bypassed, .outOfDate, .current: return true
            case .notApplied, .disconnected, .replaced: return false
            }
        }
    }

    func standing(_ model: RoomCorrectionModel) -> Standing {
        guard isApplied else { return .notApplied }
        guard let serial = model.vm.selectedDevice?.serial, serial == writtenSerial else {
            return .disconnected
        }
        // Sweeps and writes change its filters, gains and crossovers, and put
        // them back themselves.
        if isBusy || isSwitching || model.run.isRunning || model.run.holdsDevice {
            return settled == .current && model.design.isStale ? .outOfDate : settled
        }
        settled = settledStanding(model)
        return settled
    }

    private func settledStanding(_ model: RoomCorrectionModel) -> Standing {
        // A switch that failed part-way has its own message to show.
        guard comparison?.failure != nil || written.allSatisfy({ isHeld($0, by: model.vm) })
        else { return .replaced }
        if isBypassed { return .bypassed }
        return isCurrent(model) ? .current : .outOfDate
    }

    private func isHeld(_ plan: ChannelApplyPlan, by vm: DSPViewModel) -> Bool {
        let live = vm.channelData[plan.destinationChannel] ?? []
        let gain: Float?
        switch plan.destination {
        case .outputGain(let output):
            gain = vm.outputGainDB.indices.contains(output) ? vm.outputGainDB[output] : nil
        case .inputPreamp(let channel):
            gain = vm.preampDB.indices.contains(channel) ? vm.preampDB[channel] : nil
        }
        guard let gain, live.count >= plan.bands.count else { return false }
        return abs(gain - (isBypassed ? plan.bypassedGainDb : plan.compensatedGainDb)) < 0.05
            && zip(live, plan.bands).allSatisfy {
                CorrectionApplier.matches($0, isBypassed ? FilterParams() : $1)
            }
    }

    /// The gain a channel had before the correction it is carrying, or nil when
    /// it carries none from here.
    func gainBeforeCorrection(_ destination: ChannelApplyPlan.Destination,
                              on vm: DSPViewModel) -> Float? {
        guard let serial = vm.selectedDevice?.serial, serial == writtenSerial,
              let plan = written.first(where: { $0.destination == destination }),
              isHeld(plan, by: vm) else { return nil }
        return plan.originalGainDb
    }

    /// Whether what was written is what this session would write now.
    func isCurrent(_ model: RoomCorrectionModel) -> Bool {
        // Checked first because it is cheap, and true throughout a target drag.
        guard isApplied, !model.design.isStale else { return false }
        let now = plans(model)
        return now.count == written.count && zip(now, written).allSatisfy {
            // A crossover is only in a plan while the device lacks it.
            $0.crossover == nil
                && $0.destinationChannel == $1.destinationChannel
                && $0.bands == $1.bands
                && abs($0.compensatedGainDb - $1.compensatedGainDb) < 0.01
        }
    }

    /// For a new calculation. What was written stays on the device, and so does
    /// the means to bypass it. What was measured goes, unless the calculation
    /// came out the same.
    func calculationChanged(_ model: RoomCorrectionModel) {
        let channels = Set(model.design.fittedChannels)
        if channels != offered || selected.isEmpty { selected = channels }
        offered = channels
        state = .idle
        guard !isCurrent(model) else { return }
        residual = [:]
        forgetResults()
    }

    /// For measurements thrown away. The device keeps what was written, and
    /// the switch that bypasses it.
    func correctionDiscarded() {
        guard !isBusy else { return }
        selected = []
        offered = []
        state = .idle
        residual = [:]
        forgetResults()
    }

    private func forgetResults() {
        verifyState = .idle
        results = []
        levelAgreement = nil
    }

    // MARK: - Writing

    func apply(_ model: RoomCorrectionModel) {
        guard !model.design.isStale else { return }
        write(plans(model), model: model)
    }

    private func write(_ plans: [ChannelApplyPlan], model: RoomCorrectionModel) {
        guard !isBusy, !isSwitching, !model.run.holdsDevice, !plans.isEmpty else { return }
        // Identity and routing are captured now, from the state the correction
        // was calculated against, and checked again inside the transaction.
        let serial = model.vm.selectedDevice?.serial
        let applier = CorrectionApplier(target: model.vm,
                                        expectedSerial: serial,
                                        expectedRouting: model.vm.matrixRouting)
        writing = applier.$state.sink { [weak self] in self?.state = $0 }
        // Whatever was measured described the previous write.
        forgetResults()
        Task {
            await applier.apply(plans)
            state = applier.state
            // A write that failed left the device as it was, bypassed or not.
            guard case .applied = applier.state else {
                residual = written.reduce(into: [:]) {
                    if $1.residualDb != 0 { $0[$1.speakerIndex] = $1.residualDb }
                }
                return
            }
            hold(plans, on: model.vm, serial: serial)
        }
    }

    /// Rebuilds the comparison with it, so that it cannot bypass to a level
    /// that is no longer there.
    private func hold(_ plans: [ChannelApplyPlan], on target: CorrectionApplyTarget,
                      serial: String?) {
        written = plans
        writtenSerial = serial
        settled = .current
        let comparison = CorrectionComparison(target: target, expectedSerial: serial,
                                              plans: plans)
        comparing = comparison.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
        self.comparison = comparison
    }

    // MARK: - Verifying

    func verify(_ model: RoomCorrectionModel) {
        guard !isBusy, !isSwitching, !isBypassed, !model.run.holdsDevice else { return }
        let verifier = CorrectionVerifier(session: model.run.session, design: model.design)
        let states = verifier.$state.sink { [weak self] in self?.verifyState = $0 }
        isStopping = false
        model.run.session.clearCancellation()
        results = []
        levelAgreement = nil
        Task {
            // What is on the device, whatever has been ticked since.
            await verifier.verify(plans: written, model: model)
            states.cancel()
            // Stopped on request, which needs no explaining.
            verifyState = isStopping ? .idle : verifier.state
            results = verifier.results
            levelAgreement = verifier.levelAgreement
        }
    }

    func stopVerifying(_ model: RoomCorrectionModel) {
        isStopping = true
        model.run.session.cancel()
    }

    /// Closes the small level difference verification found.
    ///
    /// The filters are right and only the level is out, so this is a plain gain
    /// nudge. Offered once: a second pass would chase what remeasuring cannot
    /// resolve.
    func evenOutLevels(_ model: RoomCorrectionModel) {
        guard !isBusy, !isSwitching, !isBypassed, residual.isEmpty,
              let offsets = levelAgreement?.residualOffsets, !offsets.isEmpty else { return }
        // Only the differences between the offsets carry the fix, so they are
        // shifted down until none is positive. Otherwise closing a dB could put
        // a gain above unity. The shift moves every channel, so all are written.
        let highest = offsets.values.max() ?? 0
        residual = offsets.mapValues { $0 - highest }
        write(written.map { $0.nudged(by: residual[$0.speakerIndex] ?? 0) }, model: model)
    }

    // MARK: - Tests

    /// Part-way through, which cannot be reached without a device.
    func stub(written: [ChannelApplyPlan], results: [VerificationResult],
              target: CorrectionApplyTarget) async {
        for plan in written {
            await target.writeBank(plan.bands, to: plan.destinationChannel,
                                   destination: plan.destination,
                                   gainDb: plan.compensatedGainDb,
                                   from: plan.originalGainDb)
            if let crossover = plan.crossover {
                for (band, params) in crossover.bands.enumerated() {
                    target.writeCrossoverBand(channel: crossover.channel, localBand: band,
                                              params: params)
                }
            }
        }
        hold(written, on: target, serial: target.deviceSerial)
        state = .applied
        self.results = results
        levelAgreement = results.isEmpty ? nil : LevelAgreement(results: results)
    }

    /// A write or a check part-way through, or one that did not work.
    func stub(state: CorrectionApplier.State, verifying: CorrectionVerifier.State = .idle) {
        self.state = state
        verifyState = verifying
    }
}
