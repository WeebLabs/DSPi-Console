import Foundation

/// Quality assessment for a single capture.
///
/// The spec is explicit that validity must not be reduced to one green check
/// (section 5.6), and the reason is practical: a measurement can be unusable
/// for several unrelated causes, and telling the user only "failed" leaves them
/// guessing which. Every metric here is retained and shown, and the verdict is
/// derived from them rather than replacing them.
struct CaptureQuality: Equatable {

    /// Highest absolute sample seen, in dBFS.
    var peakDbfs: Double = -120
    /// Number of samples at or beyond full scale.
    var clippedSampleCount: Int = 0

    /// Nothing at all arrived: a muted or misrouted microphone, since even a
    /// silent room produces some noise.
    var isSilent: Bool = false

    /// How far the response stands above the noise. Known only once the sweep
    /// has been deconvolved.
    var noiseMargin: NoiseMargin?

    /// Fraction of the expected capture that actually arrived. Short of 1 means
    /// the recording was truncated, and the tail of the impulse response with it.
    var completeness: Double = 1

    /// Dropped input buffers reported by the capture device.
    var captureDropouts: Int = 0
    /// Render callbacks that ran dry during playback.
    var playbackUnderruns: Int = 0
    /// Whether the DSPi latched a clip during the sweep.
    var deviceClipped: Bool = false

    /// Whether the microphone calibration spans the analysis range. Outside its
    /// range the core holds the endpoint value rather than extrapolating, so a
    /// short file is usable but the result is less trustworthy at the edges.
    var calibrationCoversRange: Bool = true
    var hasCalibration: Bool = true

    /// Something other than the room or the level spoiled the recording, so
    /// playing the same sweep again is the cure.
    var wasInterrupted: Bool {
        captureDropouts > 0 || playbackUnderruns > 0
            || completeness < QualityThresholds.standard.minimumCompleteness
    }

    var clipped: Bool { clippedSampleCount > 0 || deviceClipped }
}

/// What to do with a capture.
enum QualityVerdict: Equatable {
    /// Usable, with nothing worth mentioning.
    case pass
    /// Usable, but the user should know why it is not ideal.
    case warn([String])
    /// Not usable. Accepting it would produce a correction built on a
    /// measurement that does not describe the room.
    case fail([String])

    var isUsable: Bool {
        switch self {
        case .pass, .warn: return true
        case .fail: return false
        }
    }

    var messages: [String] {
        switch self {
        case .pass: return []
        case .warn(let reasons), .fail(let reasons): return reasons
        }
    }
}

/// Thresholds, gathered so they are stated once and can be tuned together.
struct QualityThresholds {
    /// Response over noise, in dB, below which a frequency is not corrected.
    /// Noise moves a point by about 2 dB here.
    var minimumSnrDb: Double = 10
    /// What the level check aims for: about 1 dB a point, and half that once
    /// several positions are averaged.
    var targetSnrDb: Double = 15
    /// Peak above this risks clipping even if no sample actually hit full scale.
    var peakWarningDbfs: Double = -3
    /// Any less of the expected capture than this and the tail is gone.
    var minimumCompleteness: Double = 0.98

    static let standard = QualityThresholds()
}

/// How far one speaker's response stands above the noise, over the range it
/// plays.
///
/// Compared after deconvolution, frequency by frequency. A comparison of raw
/// recorded levels says very little: rooms rumble far below anything being
/// measured, and a sweep recovers from well under the noise.
struct NoiseMargin: Equatable {
    struct Point: Equatable {
        let hz: Double
        let snrDb: Double
    }

    /// A third of an octave each, over the range the speaker plays and wherever
    /// noise hides whether it does. Empty if it was not heard at all.
    private(set) var points: [Point]
    let isSubwoofer: Bool

    var isHeard: Bool { !points.isEmpty }
    var worst: Point? { points.min { $0.snrDb < $1.snrDb } }

    /// Clear of the noise by this much, a frequency is certainly the speaker.
    static let clearDb = 6.0
    /// How far below its own level a speaker still counts as playing. The same
    /// 6 dB that decides how far down it is corrected.
    private static let rollOffDb = 6.0

    /// Lowest frequency from which everything up is accurate enough, or nil if
    /// all of it is.
    func reliableFromHz(minimumSnrDb: Double = QualityThresholds.standard.minimumSnrDb)
        -> Double? {
        guard let last = points.lastIndex(where: { $0.snrDb < minimumSnrDb }) else { return nil }
        return last + 1 < points.count ? points[last + 1].hz : .infinity
    }

    /// Losing the deepest bass leaves a correction worth having. Losing more
    /// than that does not.
    var isUsable: Bool {
        isHeard && (reliableFromHz() ?? 0) <= (isSubwoofer ? 40 : 200)
    }

    /// The same speaker and room with a louder or longer sweep.
    func raised(by db: Double) -> NoiseMargin {
        var raised = self
        raised.points = points.map { Point(hz: $0.hz, snrDb: $0.snrDb + db) }
        return raised
    }

    /// Judged only from here up, once it is known the speaker plays nothing
    /// lower: noise there costs the correction nothing.
    func above(_ hz: Double) -> NoiseMargin {
        NoiseMargin(points: points.filter { $0.hz >= hz * 0.99 }, isSubwoofer: isSubwoofer)
    }

    init(points: [Point], isSubwoofer: Bool = false) {
        self.points = points
        self.isSubwoofer = isSubwoofer
    }

    init(responseDb: [Double], noiseDb: [Double], frequencies: [Double],
         sweptHz: ClosedRange<Double>, isSubwoofer: Bool) {
        self.isSubwoofer = isSubwoofer
        points = []
        guard frequencies.count > 1, responseDb.count == frequencies.count,
              noiseDb.count == frequencies.count else { return }

        // The ends of a sweep are faded, and above 16 kHz nothing depends on it.
        let low = max(20, sweptHz.lowerBound * 1.15)
        let high = min(16000, sweptHz.upperBound * 0.85)
        let perOctave = 1 / log2(frequencies[1] / frequencies[0])
        let reach = max(1, Int((perOctave / 6).rounded()))

        // The noise is already an average over a third of an octave. The response
        // includes it, so it comes off again.
        let power = responseDb.map { pow(10, $0 / 10) }
        struct Band { let hz, signal, noise: Double }
        let bands: [Band] = frequencies.indices.compactMap { index in
            guard frequencies[index] >= low, frequencies[index] <= high else { return nil }
            let span = max(0, index - reach)...min(power.count - 1, index + reach)
            let total = power[span].reduce(0, +) / Double(span.count)
            let noise = pow(10, noiseDb[index] / 10)
            return Band(hz: frequencies[index],
                        signal: 10 * log10(max(total - noise, noise * 0.03, 1e-60)),
                        noise: noiseDb[index])
        }
        func isClear(_ band: Band) -> Bool { band.signal - band.noise >= Self.clearDb }

        // The strongest click in plain noise can look like a response over a
        // narrow range, never over a whole octave.
        let clear = bands.filter(isClear).map(\.signal)
        guard let top = clear.max(), Double(clear.count) >= perOctave else { return }
        let playing = clear.filter { $0 > top - 20 }.sorted()
        let floor = playing[playing.count / 2] - Self.rollOffDb

        func plays(_ band: Band) -> Bool { isClear(band) && band.signal >= floor }
        func isHidden(_ band: Band) -> Bool {
            !isClear(band) && band.noise + Self.clearDb >= floor
        }
        guard var first = bands.firstIndex(where: plays),
              var last = bands.lastIndex(where: plays) else { return }
        while first > 0, isHidden(bands[first - 1]) { first -= 1 }
        while last < bands.count - 1, isHidden(bands[last + 1]) { last += 1 }
        points = bands[first...last].filter { plays($0) || isHidden($0) }
            .map { Point(hz: $0.hz, snrDb: $0.signal - $0.noise) }
    }
}

// MARK: - Analysis

enum MeasurementQualityAnalyzer {

    /// Assess a capture against the sweep it was supposed to record.
    ///
    /// `expectedSamples` is what the sweep asked for; comparing against the
    /// actual length is how a truncated recording is caught, which otherwise
    /// looks like a perfectly good measurement of a room with no reverberation.
    static func analyze(recording: [Float],
                        sweep: RoomCorrectionCore.SweepSpec,
                        captureSampleRate: Double,
                        captureDropouts: Int = 0,
                        playbackUnderruns: Int = 0,
                        deviceClipped: Bool = false,
                        calibration: RoomCorrectionCore.Calibration? = nil,
                        analysisRange: ClosedRange<Double> = 20...20000) -> CaptureQuality {
        var quality = CaptureQuality()
        quality.captureDropouts = captureDropouts
        quality.playbackUnderruns = playbackUnderruns
        quality.deviceClipped = deviceClipped

        if let calibration {
            quality.hasCalibration = true
            quality.calibrationCoversRange = calibration.covers(minHz: analysisRange.lowerBound,
                                                                maxHz: analysisRange.upperBound)
        } else {
            quality.hasCalibration = false
            quality.calibrationCoversRange = false
        }

        guard !recording.isEmpty, captureSampleRate > 0 else {
            quality.isSilent = true
            return quality
        }

        // Expected length is computed at the *capture* rate, not the playback
        // rate. The two devices are independent, and using the wrong one would
        // report a false truncation on any system where they differ.
        let expectedSeconds = sweep.preRollSeconds + sweep.durationSeconds + sweep.postRollSeconds
        let expectedSamples = Int(expectedSeconds * captureSampleRate)
        quality.completeness = expectedSamples > 0
            ? min(1.0, Double(recording.count) / Double(expectedSamples))
            : 1.0

        var peak: Float = 0
        var clipped = 0
        for sample in recording {
            let magnitude = abs(sample)
            if magnitude > peak { peak = magnitude }
            if magnitude >= 0.999 { clipped += 1 }
        }
        quality.peakDbfs = dbfs(Double(peak))
        quality.clippedSampleCount = clipped
        // Far below the self-noise of any microphone.
        quality.isSilent = peak < 1e-6

        return quality
    }

    /// Turn metrics into a decision.
    ///
    /// Failures are the conditions under which the measurement does not
    /// describe the room; warnings are conditions under which it does, but less
    /// well than it could.
    static func verdict(for quality: CaptureQuality,
                        thresholds: QualityThresholds = .standard) -> QualityVerdict {
        if quality.isSilent {
            return .fail(["The microphone produced no audio. Check that it is not muted."])
        }
        var failures: [String] = []
        var warnings: [String] = []

        if quality.clippedSampleCount > 0 {
            failures.append("The microphone input clipped on \(quality.clippedSampleCount) "
                            + "samples. Lower the level and measure again.")
        }
        if quality.deviceClipped {
            failures.append("The DSPi reported clipping during the sweep. Lower the output "
                            + "level and measure again.")
        }
        if quality.captureDropouts > 0 {
            failures.append("The recording dropped \(quality.captureDropouts) buffers, so part "
                            + "of the response is missing.")
        }
        if quality.playbackUnderruns > 0 {
            failures.append("Playback ran dry \(quality.playbackUnderruns) times, so the sweep "
                            + "that reached the speaker was not the one that was measured against.")
        }
        if quality.completeness < thresholds.minimumCompleteness {
            let percent = Int((quality.completeness * 100).rounded())
            failures.append("Only \(percent)% of the expected recording arrived, so the tail of "
                            + "the response is missing.")
        }
        if let margin = quality.noiseMargin, !margin.isUsable {
            failures.append(margin.isHeard
                            ? "Room noise drowned out too much of this sweep. Turn the volume "
                                + "up or quieten the room, then measure it again."
                            : "The microphone did not hear this channel.")
        }

        if failures.isEmpty {
            if let from = quality.noiseMargin?.reliableFromHz(
                minimumSnrDb: thresholds.minimumSnrDb) {
                warnings.append(String(format: "Room noise hid the bass below %.0f Hz, so it "
                                       + "will be left uncorrected.", from))
            }
            if quality.peakDbfs > thresholds.peakWarningDbfs {
                warnings.append(String(format: "The input peaked at %.1f dBFS, close to clipping.",
                                       quality.peakDbfs))
            }
            if !quality.hasCalibration {
                warnings.append("No microphone calibration is loaded, so the measured tonal "
                                + "balance is only as accurate as the microphone.")
            } else if !quality.calibrationCoversRange {
                warnings.append("The calibration file does not cover the whole analysis range; "
                                + "outside it the last known value is held rather than "
                                + "extrapolated.")
            }
        }

        if !failures.isEmpty { return .fail(failures) }
        if !warnings.isEmpty { return .warn(warnings) }
        return .pass
    }

    // MARK: - Signal helpers

    static func dbfs(_ amplitude: Double) -> Double {
        amplitude <= 1e-12 ? -120 : 20 * log10(amplitude)
    }
}
