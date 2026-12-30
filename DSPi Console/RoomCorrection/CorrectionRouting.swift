import Foundation

/// What a measurement session drives, and where its filters go.
///
/// Everything here follows from one fact: **host playback can only drive
/// inputs.** The DSPi presents itself to CoreAudio as an output device whose
/// channels are the DSPi's USB *inputs*, so a sweep always enters at an input
/// and emerges wherever the matrix, crossovers and bass management send it.
///
/// Full design and reasoning: `Documentation/room_correction_measurement_modes.md`.
enum MeasurementMode: String, CaseIterable, Codable {
    /// Drive one input channel and measure the complete acoustic result of that
    /// program channel, across however many drivers reproduce it.
    ///
    /// What 3.1, 5.1 and 7.1 need, and what a multi-way speaker needs. Bass
    /// management splitting front left into a high-passed speaker and a
    /// low-passed subwoofer is the normal case, not an obstacle.
    case inputChannels

    /// Force a known path from one input to one target output, and measure that
    /// speaker alone.
    ///
    /// For individual speakers, and for systems where outputs feed different
    /// things. A multi-way speaker cannot be meaningfully corrected this way,
    /// since it measures drivers rather than their summed result.
    case outputChannels

    var displayName: String {
        switch self {
        case .inputChannels: return "Input channels"
        case .outputChannels: return "Output channels"
        }
    }

    var summary: String {
        switch self {
        case .inputChannels:
            return "Measure each program channel through your whole speaker system, "
                 + "including bass management, and correct the input. Use this for "
                 + "active multi-way speakers whose drivers have their own outputs."
        case .outputChannels:
            return "Measure each speaker and subwoofer on its own through a temporary "
                 + "direct path, and correct that output. Use this whenever each output "
                 + "feeds one complete speaker, including surround layouts."
        }
    }
}

/// One thing the session will measure.
struct MeasurementTarget: Identifiable, Equatable {
    /// Index in the mode's own numbering: an input index, or an output index.
    let index: Int
    /// USB input channel a sweep must be played into.
    let driveInput: Int
    /// Outputs that will make sound. More than one is normal in input mode and
    /// means bass management is doing its job.
    let excitedOutputs: [Int]

    var id: Int { index }
}

/// Why a target cannot be measured.
enum RoutingObstacle: Equatable {
    /// Nothing is routed from this input, so driving it would be silent.
    case inputReachesNothing(inputIndex: Int)
    /// The output is switched off in the matrix and would render silence.
    case outputDisabled(outputIndex: Int)
    /// The host cannot address the input needed to drive this target.
    case notAddressable(index: Int, addressableInputs: Int)
    /// The upmixer derives channels downstream of the input EQ, so a correction
    /// on one input also changes what is derived from it.
    case upmixerActive

    func describe(outputName: (Int) -> String, inputName: (Int) -> String) -> String {
        switch self {
        case .inputReachesNothing(let input):
            return "\(inputName(input)) is not routed to any enabled output, so it "
                 + "would play silence."
        case .outputDisabled(let output):
            return "\(outputName(output)) is switched off in the matrix mixer, so it "
                 + "would render silence."
        case .notAddressable(_, let addressable):
            return "The device is configured for \(addressable) channel"
                 + (addressable == 1 ? "" : "s")
                 + " in Audio MIDI Setup, so this one cannot be driven."
        case .upmixerActive:
            return "The stereo upmixer derives channels downstream of the input EQ, so "
                 + "correcting an input also changes the channels derived from it."
        }
    }
}

/// What a mode can measure, and what it cannot.
struct RoutingPlan: Equatable {
    let mode: MeasurementMode
    let targets: [MeasurementTarget]
    /// Keyed by the mode's index.
    let obstacles: [Int: RoutingObstacle]
    /// Applies to the plan rather than one target.
    let warnings: [RoutingObstacle]

    var isUsable: Bool { !targets.isEmpty }

    func target(at index: Int) -> MeasurementTarget? { targets.first { $0.index == index } }
    func obstacle(at index: Int) -> RoutingObstacle? { obstacles[index] }
}

/// The temporary device configuration one output-mode sweep needs.
///
/// Output mode does not hunt for a path that happens to exist; it makes one.
/// Stated as a value so it can be applied, restored and tested without a device.
struct ForcedPath: Equatable {
    /// USB input to drive.
    let driveInput: Int
    /// The only output that should be routed from it.
    let targetOutput: Int
    /// Input PEQ bank to bypass: the driven input is synthetic, so whatever the
    /// user has on it is irrelevant and would only colour the measurement.
    let bypassInputBank: Int
    /// Output PEQ bank to bypass. Safe because the correction replaces it.
    let bypassOutputBank: Int
    /// Outputs whose crossover is off for the sweep. Never one that protects a
    /// tweeter or midrange driver.
    let bypassCrossoversOn: [Int]

    /// True when the path is being built to *hear* the correction rather than
    /// to measure the room through it.
    ///
    /// Verification has to run with the corrected bank live - that is the whole
    /// point of it. The driven input's bank still comes off, since the
    /// prediction being checked knows nothing about it.
    var keepsCorrectionOn: Bool = false
}

extension RoutingValidator {
    /// The same isolation as a measurement sweep, with the filters left on.
    func verificationPath(forOutput output: Int) -> ForcedPath {
        var path = forcedPath(forOutput: output)
        path.keepsCorrectionOn = true
        return path
    }
}

/// Reads the live matrix and works out what each mode can measure.
///
/// Pure logic over a snapshot rather than the view model, so it tests without a
/// device and so a saved project can re-validate before anything is written.
struct RoutingValidator {
    /// `routing[input][output]`, as `DSPViewModel.matrixRouting` holds it.
    let routing: [[Bool]]
    let activeInputCount: Int
    let outputCount: Int
    let outputEnabled: [Bool]
    let upmixerActive: Bool
    /// Channels the host can address on the playback device, from the
    /// configured CoreAudio mode.
    let addressableInputs: Int

    init(routing: [[Bool]],
         activeInputCount: Int,
         outputCount: Int,
         outputEnabled: [Bool],
         upmixerActive: Bool,
         addressableInputs: Int? = nil) {
        self.routing = routing
        self.activeInputCount = activeInputCount
        self.outputCount = outputCount
        self.outputEnabled = outputEnabled
        self.upmixerActive = upmixerActive
        self.addressableInputs = addressableInputs ?? activeInputCount
    }

    // MARK: Matrix queries

    func isOutputUsable(_ output: Int) -> Bool {
        output >= 0 && output < outputCount
            && output < outputEnabled.count && outputEnabled[output]
    }

    /// Outputs an input feeds, ignoring ones switched off.
    func outputsFedBy(_ input: Int) -> [Int] {
        guard input >= 0, input < routing.count else { return [] }
        return (0..<min(outputCount, routing[input].count))
            .filter { routing[input][$0] && isOutputUsable($0) }
    }

    func inputsFeeding(_ output: Int) -> [Int] {
        (0..<min(activeInputCount, routing.count)).filter { input in
            output < routing[input].count && routing[input][output]
        }
    }

    // MARK: Plans

    /// What input mode can measure: an input that reaches something audible.
    func inputPlan() -> RoutingPlan {
        var targets: [MeasurementTarget] = []
        var obstacles: [Int: RoutingObstacle] = [:]

        for input in 0..<activeInputCount {
            if input >= addressableInputs {
                obstacles[input] = .notAddressable(index: input,
                                                   addressableInputs: addressableInputs)
                continue
            }
            let outputs = outputsFedBy(input)
            if outputs.isEmpty {
                obstacles[input] = .inputReachesNothing(inputIndex: input)
                continue
            }
            targets.append(MeasurementTarget(index: input,
                                             driveInput: input,
                                             excitedOutputs: outputs))
        }

        return RoutingPlan(mode: .inputChannels,
                           targets: targets,
                           obstacles: obstacles,
                           warnings: upmixerActive ? [.upmixerActive] : [])
    }

    /// What output mode can measure.
    ///
    /// Every enabled output, because the path is forced rather than discovered.
    /// The only requirements are that the output is switched on and that the
    /// host can address at least one input to drive it with.
    func outputPlan() -> RoutingPlan {
        var targets: [MeasurementTarget] = []
        var obstacles: [Int: RoutingObstacle] = [:]

        guard addressableInputs > 0 else {
            for output in 0..<outputCount {
                obstacles[output] = .notAddressable(index: output, addressableInputs: 0)
            }
            return RoutingPlan(mode: .outputChannels, targets: [],
                               obstacles: obstacles, warnings: [])
        }

        for output in 0..<outputCount {
            guard isOutputUsable(output) else {
                obstacles[output] = .outputDisabled(outputIndex: output)
                continue
            }
            targets.append(MeasurementTarget(index: output,
                                             driveInput: driveInput(for: output),
                                             excitedOutputs: [output]))
        }

        return RoutingPlan(mode: .outputChannels,
                           targets: targets,
                           obstacles: obstacles,
                           warnings: [])
    }

    /// Which input to drive for an output-mode sweep.
    ///
    /// Prefers an input already wired to that output, purely so the forced
    /// configuration differs as little as possible from what the user had.
    /// Falls back to input 0, which is always addressable when anything is.
    func driveInput(for output: Int) -> Int {
        let existing = inputsFeeding(output).first { $0 < addressableInputs }
        return existing ?? 0
    }

    /// The temporary configuration one output-mode sweep needs.
    func forcedPath(forOutput output: Int,
                    bypassCrossovers: Bool = false) -> ForcedPath {
        let input = driveInput(for: output)
        return ForcedPath(driveInput: input,
                          targetOutput: output,
                          bypassInputBank: input,
                          bypassOutputBank: output,
                          bypassCrossoversOn: bypassCrossovers ? [output] : [])
    }

    func plan(for mode: MeasurementMode) -> RoutingPlan {
        mode == .inputChannels ? inputPlan() : outputPlan()
    }

    /// Which mode to offer first.
    ///
    /// Per output, because that is what lets each speaker and subwoofer be
    /// corrected without its crossover and matched on its own. The exception is
    /// a speaker whose drivers have their own outputs: correcting those one at a
    /// time would correct drivers rather than the speaker.
    func suggestedMode(hasSeparateDrivers: Bool = false) -> MeasurementMode {
        hasSeparateDrivers && inputPlan().isUsable ? .inputChannels : .outputChannels
    }
}

extension RoutingValidator {
    /// Build from the live view model.
    ///
    /// `addressableInputs` comes from the configured CoreAudio mode: a device
    /// configured for stereo cannot be measured as 7.1 however the matrix is
    /// wired.
    init(viewModel: DSPViewModel, addressableInputs: Int? = nil) {
        self.init(routing: viewModel.matrixRouting,
                  activeInputCount: viewModel.numMatrixInputs,
                  outputCount: viewModel.numOutputChannels,
                  outputEnabled: viewModel.outputEnabled,
                  upmixerActive: viewModel.upmix.runningProfile(
                    inputCount: viewModel.activeInputChannels) != nil,
                  addressableInputs: addressableInputs)
    }
}

// MARK: - Crossover disclosure

/// A crossover the user should be told about before measuring.
///
/// Switched off for the sweep by default, so each speaker is corrected as it is
/// and the crossover goes on top. The exception is one that protects a tweeter
/// or midrange driver, which stays on whatever the user picks.
struct CrossoverDisclosure: Identifiable, Equatable {
    let outputIndex: Int
    /// Human-readable, e.g. "8th-order high-pass at 2.0 kHz".
    let description: String
    /// True for a high-pass, which is the case that can protect a driver.
    let isHighPass: Bool
    /// Corner frequency, for the warning text.
    let cornerHz: Double

    var id: Int { outputIndex }

    /// Reads one output's crossover bank.
    ///
    /// Returns nil when there is nothing to disclose: no crossover bands, or
    /// every one of them already bypassed by the user.  Only the active bands
    /// count, since a bypassed crossover neither shapes the sweep nor protects
    /// a driver, and mentioning it would be noise.
    static func read(outputIndex: Int, bands: [FilterParams]) -> CrossoverDisclosure? {
        let active = bands.filter { $0.type.isCrossover && !$0.bypass }
        guard !active.isEmpty else { return nil }

        // The high-pass is the one that matters most: it is what removes a
        // driver's protection when bypassed, so it sets both the flag and the
        // quoted corner.  A band-pass output has both, and names both.
        let highPasses = active.filter { $0.type.crossoverIsLowPass == false }
        let governing = highPasses.max { $0.freq < $1.freq } ?? active[0]

        let described = active
            .sorted { $0.freq < $1.freq }
            .map(describe)
            .joined(separator: " and ")

        return CrossoverDisclosure(outputIndex: outputIndex,
                                   description: described,
                                   isHighPass: !highPasses.isEmpty,
                                   cornerHz: Double(governing.freq))
    }

    /// e.g. "LR4 high-pass at 80 Hz".
    private static func describe(_ band: FilterParams) -> String {
        let family = band.type.crossoverFamily?.shortName ?? ""
        let shape = band.type.crossoverIsLowPass == true ? "low-pass" : "high-pass"
        let corner = band.freq >= 1000
            ? String(format: "%.2f kHz", band.freq / 1000)
            : String(format: "%.0f Hz", band.freq)
        return "\(family)\(band.type.crossoverOrder) \(shape) at \(corner)"
    }

    /// What switching this one off means for the speaker, or nil when it does
    /// not expose the speaker to anything it was being spared.
    func bypassCaution(sweepStartHz: Double) -> String? {
        guard isHighPass else { return nil }
        return String(format: "The sweep plays from %.0f Hz through this speaker without "
                      + "its high-pass. Keep it on if this output drives a tweeter or a "
                      + "midrange driver.", sweepStartHz)
    }
}


extension RoutingValidator {
    /// Every crossover the user should be told about before an output-mode run.
    ///
    /// Input mode never calls this: it measures the system as configured, so
    /// the crossovers are part of what is being corrected rather than something
    /// standing in the way.
    static func crossoverDisclosures(forOutputs outputs: [Int],
                                     crossoverBands: [Int: [FilterParams]])
    -> [CrossoverDisclosure] {
        outputs.sorted().compactMap { output in
            CrossoverDisclosure.read(outputIndex: output,
                                     bands: crossoverBands[output] ?? [])
        }
    }
}
