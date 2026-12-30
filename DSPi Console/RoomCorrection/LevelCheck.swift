import Foundation

/// How one channel's sweeps are played.
struct SweepSetting: Equatable {
    var levelDbfs: Double = -24
    var seconds: Double = 8
}

/// What stops a channel being measured well that only the user can put right.
enum LevelProblem: Equatable {
    case notHeard
    /// Overloads the microphone even at the quietest setting.
    case tooLoud
    /// Room noise covers the response below this frequency, or all of it. More
    /// volume would help by this much, or not at all if the microphone has no
    /// room left for it.
    case noisy(belowHz: Double, volumeDb: Double?)

    /// Without a level that works there is nothing to measure with.
    var blocksMeasuring: Bool {
        switch self {
        case .notHeard, .tooLoud: return true
        case .noisy: return false
        }
    }

    func explanation(_ name: String) -> String {
        switch self {
        case .notHeard:
            return "The microphone did not hear \(name). Check that its amplifier is on, "
                + "the volume is up, and the right microphone is selected."
        case .tooLoud:
            return "\(name) overloads the microphone even at the quietest test level. "
                + "Turn the volume down."
        case .noisy(let hz, let volume):
            let cure = volume.map {
                String(format: "Turn the volume up by about %.0f dB or quieten the room",
                       max(1, $0.rounded(.up)))
            } ?? "Quieten the room"
            // Bass is lost quietly; more than that is not worth correcting from.
            guard hz <= 200 else {
                return "Room noise covers most of \(name). \(cure), then check again."
            }
            return String(format: "Room noise covers \(name) below %.0f Hz. ", hz)
                + "\(cure) and check again, or carry on and that bass is left uncorrected."
        }
    }
}

/// Decides how loud and how long a sweep has to be, from the ones already
/// played.
///
/// The quietest sweep that measures accurately is the right one. Where that is
/// not enough, longer comes before louder: twice the length is worth 3 dB and
/// disturbs nobody.
enum LevelPlanner {
    static let quietestDbfs = -60.0
    /// Where testing starts. Nothing is known about the amplifier yet.
    static let firstDbfs = -36.0
    /// About as loud as quiet music at the same volume setting.
    static let comfortableDbfs = -20.0
    /// About as loud as loud music. Past this it is the user's volume control
    /// that should move, not the sweep.
    static let loudestDbfs = -12.0
    static let longestSeconds = 16.0
    static let testSeconds = 3.0
    /// Kept between the loudest sample recorded and full scale.
    static let microphoneHeadroomDb = 6.0

    enum Step: Equatable {
        case test(levelDbfs: Double)
        case use(SweepSetting, LevelProblem?)
    }

    static func gainDb(seconds: Double, over reference: Double) -> Double {
        10 * log10(seconds / reference)
    }

    /// The loudest level that neither the listener nor the microphone minds.
    private static func ceiling(_ level: Double, peakDbfs: Double) -> Double {
        max(quietestDbfs, min(loudestDbfs, level - microphoneHeadroomDb - peakDbfs))
    }

    static func next(after quality: CaptureQuality, played: SweepSetting,
                     usualSeconds: Double,
                     thresholds: QualityThresholds = .standard) -> Step {
        let level = played.levelDbfs
        if quality.clipped {
            guard level > quietestDbfs else {
                return .use(SweepSetting(levelDbfs: level, seconds: usualSeconds), .tooLoud)
            }
            return .test(levelDbfs: max(quietestDbfs, level - 12))
        }

        let ceiling = ceiling(level, peakDbfs: quality.peakDbfs)
        let canGoLouder = level < ceiling - 0.5
        guard let margin = quality.noiseMargin, let worst = margin.worst else {
            return canGoLouder ? .test(levelDbfs: min(level + 12, ceiling))
                : .use(SweepSetting(levelDbfs: level, seconds: usualSeconds), .notHeard)
        }
        // Too buried to say how far. Often it is the end of the speaker's range,
        // and one louder try shows there is nothing there to measure.
        if worst.snrDb < NoiseMargin.clearDb, canGoLouder {
            let limit = level < comfortableDbfs - 0.5 ? min(comfortableDbfs, ceiling) : ceiling
            return .test(levelDbfs: min(level + 12, limit))
        }

        func short(_ setting: SweepSetting) -> Double {
            thresholds.targetSnrDb - worst.snrDb - (setting.levelDbfs - level)
                - gainDb(seconds: setting.seconds, over: played.seconds)
        }
        var setting = SweepSetting(levelDbfs: level, seconds: usualSeconds)
        setting.levelDbfs = max(-40, level + short(setting))
        setting.levelDbfs = min(setting.levelDbfs, comfortableDbfs, ceiling)
        if short(setting) > 0.5 {
            setting.seconds = min(max(longestSeconds, usualSeconds),
                                  usualSeconds * pow(10, short(setting) / 10))
        }
        if short(setting) > 0.5 {
            setting.levelDbfs = min(ceiling, setting.levelDbfs + short(setting))
        }

        let expected = margin.raised(by: setting.levelDbfs - level
                                     + gainDb(seconds: setting.seconds, over: played.seconds))
        let problem = expected.reliableFromHz(minimumSnrDb: thresholds.minimumSnrDb).map {
            LevelProblem.noisy(
                belowHz: $0,
                volumeDb: ceiling < loudestDbfs ? nil
                    : thresholds.minimumSnrDb - (expected.worst?.snrDb ?? 0))
        }
        return .use(setting, problem)
    }

    /// What to change after a sweep that did not come out well, or nil if
    /// playing it again would not help.
    static func retry(after quality: CaptureQuality, played: SweepSetting,
                      thresholds: QualityThresholds = .standard) -> SweepSetting? {
        if quality.isSilent { return nil }
        if quality.clipped {
            return played.levelDbfs > quietestDbfs
                ? SweepSetting(levelDbfs: max(quietestDbfs, played.levelDbfs - 6),
                               seconds: played.seconds)
                : nil
        }
        if quality.wasInterrupted { return played }
        guard let margin = quality.noiseMargin else { return nil }
        guard let worst = margin.worst else { return played }
        guard margin.reliableFromHz(minimumSnrDb: thresholds.minimumSnrDb) != nil else {
            return nil
        }
        // With nothing left to raise it is still worth playing again: a passing
        // car is gone the second time.
        var needed = thresholds.targetSnrDb - worst.snrDb
        var next = played
        next.seconds = max(played.seconds,
                           min(longestSeconds, played.seconds * pow(10, needed / 10)))
        needed -= gainDb(seconds: next.seconds, over: played.seconds)
        next.levelDbfs = max(played.levelDbfs,
                             min(played.levelDbfs + max(0, needed),
                                 ceiling(played.levelDbfs, peakDbfs: quality.peakDbfs)))
        return next
    }
}

/// Finds a level for every channel, and keeps the measurement chain still.
///
/// One button: everything it can settle by itself it does, and what is left in
/// `problems` needs a hand on an amplifier or a window.
@MainActor
final class LevelCheckController: ObservableObject {

    struct Finding: Equatable {
        var setting: SweepSetting
        var problem: LevelProblem?
        /// Lowest frequency the channel was heard to play, or 0 if noise hid
        /// where it stops.
        var playsFromHz = 0.0
    }

    enum CheckError: LocalizedError {
        case silentMicrophone
        case interrupted

        var errorDescription: String? {
            switch self {
            case .silentMicrophone:
                return "The microphone produced no audio. Check that it is not muted."
            case .interrupted:
                return "Audio kept dropping out. Close other audio applications and try again."
            }
        }
    }

    @Published private(set) var findings: [Int: Finding] = [:]
    /// The channel being tested right now.
    @Published private(set) var checking: Int?

    /// Watches for the measurement chain moving underneath a session.
    ///
    /// Injected so a test can drive a gain change, which CoreAudio gives no way
    /// to fake, and so the guard's own rules stay testable separately.
    let chainGuard: MeasurementChainGuard
    /// Holds the microphone at unity so the system input slider cannot scale
    /// what is measured. Injected for the same reason as the guard.
    let microphoneGain: MicrophoneGain
    /// What holding the microphone achieved, for the screen to state.
    @Published private(set) var microphoneGainOutcome: MicrophoneGain.Outcome?
    /// The microphone the findings were made with.
    private var microphoneUID: String?

    init(chainGuard: MeasurementChainGuard? = nil, microphoneGain: MicrophoneGain? = nil) {
        self.chainGuard = chainGuard ?? MeasurementChainGuard()
        self.microphoneGain = microphoneGain ?? MicrophoneGain()
    }

    // MARK: - Finding levels

    func setting(for speaker: Int) -> SweepSetting? { findings[speaker]?.setting }

    /// Channels that cannot be measured until they have been checked.
    func unchecked(_ speakers: [Int], microphone: AudioDeviceInfo) -> [Int] {
        guard microphone.uid == microphoneUID else { return speakers }
        return speakers.filter { speaker in
            findings[speaker].map { $0.problem?.blocksMeasuring ?? false } ?? true
        }
    }

    /// Forget everything, because the channel numbers now mean something else or
    /// something in the chain has changed.
    func reset() {
        findings = [:]
        microphoneUID = nil
    }

    /// Keep what a sweep had to be changed to, and what no change could cure, so
    /// the next position neither starts from nor repeats what failed at this one.
    func adopt(_ setting: SweepSetting, lostBelowHz: Double?, for speaker: Int) {
        var finding = findings[speaker] ?? Finding(setting: setting)
        finding.setting = setting
        if let lostBelowHz {
            if case .noisy(let known, _) = finding.problem, known >= lostBelowHz {} else {
                finding.problem = .noisy(belowHz: lostBelowHz, volumeDb: nil)
            }
        }
        findings[speaker] = finding
    }

    /// Plays short test sweeps through each channel until its level is known.
    ///
    /// Every channel starts quietly, whatever the last one needed: they can be
    /// on different amplifiers.
    func check(_ plans: [MeasurementSession.SpeakerPlan],
               microphone: AudioDeviceInfo,
               usualSeconds: Double,
               play: (MeasurementSession.SpeakerPlan) async throws -> CaptureQuality) async throws {
        if microphoneUID != microphone.uid { findings = [:] }
        microphoneUID = microphone.uid
        for plan in plans { findings[plan.speakerIndex] = nil }
        defer { checking = nil }

        for plan in plans {
            checking = plan.speakerIndex
            var played = SweepSetting(levelDbfs: LevelPlanner.firstDbfs,
                                      seconds: LevelPlanner.testSeconds)
            var interruptions = 0
            // Every step is louder, quieter or the last, so this ends by itself;
            // the count is for a chain that misbehaves.
            for _ in 0..<12 where findings[plan.speakerIndex] == nil {
                let quality = try await play(plan.playing(played))
                if quality.isSilent { throw CheckError.silentMicrophone }
                if quality.wasInterrupted {
                    interruptions += 1
                    guard interruptions < 3 else { throw CheckError.interrupted }
                    continue
                }
                switch LevelPlanner.next(after: quality, played: played,
                                         usualSeconds: usualSeconds) {
                case .test(let level):
                    played.levelDbfs = level
                case .use(let setting, let problem):
                    let lowest = quality.noiseMargin?.points.first
                    let isClear = (lowest?.snrDb ?? 0) >= NoiseMargin.clearDb
                    findings[plan.speakerIndex] = Finding(
                        setting: setting, problem: problem,
                        playsFromHz: isClear ? lowest?.hz ?? 0 : 0)
                }
            }
            if findings[plan.speakerIndex] == nil { throw CheckError.interrupted }
        }
    }

    // MARK: - Keeping the chain still

    /// Taking the microphone to unity is itself a change to the input gain, so
    /// it happens before the guard records the chain, or the guard would report
    /// our own write as drift.
    private func pin(_ microphone: AudioDeviceInfo) {
        microphoneGainOutcome = microphoneGain.hold(device: microphone.id)
        chainGuard.start(device: microphone.id, uid: microphone.uid)
    }

    /// Whether what is about to be measured can be compared with what already
    /// was. Channel levels come from the sweeps, so a microphone gain that
    /// moves between two of them is a wrong level rather than a rough one.
    ///
    /// With nothing measured yet there is nothing to be consistent with, so a
    /// change is simply taken as the new starting point.
    func chainProblem(before microphone: AudioDeviceInfo, hasMeasurements: Bool) -> String? {
        let moved = chainGuard.recheck(currentUID: microphone.uid)
        guard hasMeasurements, chainGuard.isWatching else {
            if moved != nil || !chainGuard.isWatching { pin(microphone) }
            return nil
        }
        return moved.map {
            $0.explanation + " Put it back, or discard the measurements and start again."
        }
    }

    /// Whether the chain moved during the measurement that just finished.
    func chainProblem(after microphone: AudioDeviceInfo) -> String? {
        chainGuard.check(currentUID: microphone.uid).map {
            $0.explanation + " Put it back and measure this position again."
        }
    }

    /// Only for tests and previews: the findings are read-only from outside so
    /// nothing in the app can invent one.
    func stub(_ findings: [Int: Finding], checking: Int? = nil, microphoneUID: String? = nil) {
        self.findings = findings
        self.checking = checking
        self.microphoneUID = microphoneUID
    }
}
