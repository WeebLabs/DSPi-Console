import XCTest
@testable import DSPi_Console

/// Measurement quality and level check
/// (automated_room_correction_spec.md sections 5.4 and 5.6).
///
/// The point of this layer is that a capture can be unusable for several
/// unrelated reasons, and the user needs to know which. So these tests check
/// not only that a bad capture is rejected, but that the rejection names the
/// cause, and that a merely imperfect capture is still accepted.
final class MeasurementQualityTests: XCTestCase {

    private let sampleRate = 48000.0

    private func sweepSpec(duration: Double = 2.0) throws -> RoomCorrectionCore.SweepSpec {
        var spec = try RoomCorrectionCore.SweepSpec(sampleRateHz: sampleRate, role: .fullRange)
        spec.durationSeconds = duration
        return spec
    }

    /// A capture with a chosen signal level and noise floor.
    private func synthesize(sweep: RoomCorrectionCore.SweepSpec,
                            signalAmplitude: Float,
                            noiseAmplitude: Float,
                            truncateTo fraction: Double = 1.0) -> [Float] {
        let total = Int((sweep.preRollSeconds + sweep.durationSeconds
                         + sweep.postRollSeconds) * sampleRate)
        let preRoll = Int(sweep.preRollSeconds * sampleRate)
        let sweepEnd = preRoll + Int(sweep.durationSeconds * sampleRate)

        var generator = SystemRandomNumberGenerator()
        var samples = [Float](repeating: 0, count: total)
        for index in 0..<total {
            // Deterministic-ish noise is unnecessary here; only levels matter.
            let noise = Float.random(in: -noiseAmplitude...noiseAmplitude, using: &generator)
            if index >= preRoll && index < sweepEnd {
                let phase = 2.0 * Double.pi * 1000.0 * Double(index) / sampleRate
                samples[index] = signalAmplitude * Float(sin(phase)) + noise
            } else {
                samples[index] = noise
            }
        }
        if fraction < 1.0 {
            samples = Array(samples.prefix(Int(Double(total) * fraction)))
        }
        return samples
    }

    // MARK: - Metrics

    func testCleanCaptureMeasuresItsOwnLevels() throws {
        let sweep = try sweepSpec()
        // 0.3 peak sine is about -13 dBFS peak, -16 dBFS RMS; noise at 0.0005
        // is roughly -70 dBFS, so SNR should be comfortably over 40 dB.
        let recording = synthesize(sweep: sweep, signalAmplitude: 0.3, noiseAmplitude: 0.0005)
        let quality = MeasurementQualityAnalyzer.analyze(recording: recording,
                                                         sweep: sweep,
                                                         captureSampleRate: sampleRate)

        XCTAssertEqual(quality.clippedSampleCount, 0)
        XCTAssertEqual(quality.peakDbfs, -10.5, accuracy: 2.0)
        XCTAssertEqual(quality.completeness, 1.0, accuracy: 0.01)
        XCTAssertFalse(quality.isSilent)
    }

    func testCompletenessCatchesATruncatedRecording() throws {
        // A truncated capture otherwise looks like a perfectly good measurement
        // of a room with no reverberation, which is the worst kind of failure:
        // plausible and wrong.
        let sweep = try sweepSpec()
        let recording = synthesize(sweep: sweep, signalAmplitude: 0.3,
                                   noiseAmplitude: 0.0005, truncateTo: 0.7)
        let quality = MeasurementQualityAnalyzer.analyze(recording: recording,
                                                         sweep: sweep,
                                                         captureSampleRate: sampleRate)
        XCTAssertEqual(quality.completeness, 0.7, accuracy: 0.02)
        XCTAssertFalse(MeasurementQualityAnalyzer.verdict(for: quality).isUsable)
    }

    func testCompletenessUsesTheCaptureRateNotThePlaybackRate() throws {
        // The two devices are independent. Using the playback rate to size the
        // expectation would report a false truncation on any system where they
        // differ, which is most of them.
        let sweep = try sweepSpec()
        let recording = synthesize(sweep: sweep, signalAmplitude: 0.3, noiseAmplitude: 0.0005)

        // Same recording, assessed as if captured at 44.1 kHz: it is now longer
        // than expected, so completeness saturates at 1 rather than exceeding it.
        let quality = MeasurementQualityAnalyzer.analyze(recording: recording,
                                                         sweep: sweep,
                                                         captureSampleRate: 44100)
        XCTAssertEqual(quality.completeness, 1.0, accuracy: 1e-9)
    }

    func testEmptyRecordingDoesNotCrash() throws {
        let quality = MeasurementQualityAnalyzer.analyze(recording: [],
                                                         sweep: try sweepSpec(),
                                                         captureSampleRate: sampleRate)
        XCTAssertEqual(quality.peakDbfs, -120)
    }

    // MARK: - Verdicts

    func testClippingFailsAndSaysSo() throws {
        let sweep = try sweepSpec()
        var recording = synthesize(sweep: sweep, signalAmplitude: 0.5, noiseAmplitude: 0.0005)
        recording[recording.count / 2] = 1.0

        let quality = MeasurementQualityAnalyzer.analyze(recording: recording,
                                                         sweep: sweep,
                                                         captureSampleRate: sampleRate)
        let verdict = MeasurementQualityAnalyzer.verdict(for: quality)
        XCTAssertFalse(verdict.isUsable)
        XCTAssertTrue(verdict.messages.contains { $0.lowercased().contains("clip") },
                      "\(verdict.messages)")
    }

    /// A speaker level from `from` up, in noise that rises towards the bass.
    private func margin(from low: Double = 50, noiseAt100Hz: Double = -40,
                        slope: Double = -9, isSubwoofer: Bool = false,
                        to high: Double = 20000) -> NoiseMargin {
        let frequencies = RoomCorrectionCore.Grid.display.frequencies
        let noise = frequencies.map { noiseAt100Hz + slope * log2($0 / 100) }
        let response = frequencies.enumerated().map { index, hz -> Double in
            let below = max(0, log2(low / hz)) * 24, above = max(0, log2(hz / high)) * 24
            return 10 * log10(pow(10, (-below - above) / 10) + pow(10, noise[index] / 10))
        }
        return NoiseMargin(responseDb: response, noiseDb: noise, frequencies: frequencies,
                           sweptHz: isSubwoofer ? 5...1000 : 10...21600,
                           isSubwoofer: isSubwoofer)
    }

    func testAQuietRoomLosesNothing() throws {
        let margin = margin()
        XCTAssertNil(margin.reliableFromHz())
        XCTAssertTrue(margin.isUsable)
        // Judged where the speaker plays, and no lower.
        let lowest = try XCTUnwrap(margin.points.first)
        XCTAssertEqual(lowest.hz, 42, accuracy: 5)
        XCTAssertEqual(try XCTUnwrap(margin.worst).hz, lowest.hz, accuracy: 0.01)
    }

    func testNoiseBelowTheSpeakersRangeCostsNothing() {
        // Louder than the speaker at 20 Hz, where it plays nothing anyway.
        let margin = margin(from: 80, noiseAt100Hz: -25, slope: -9)
        XCTAssertNil(margin.reliableFromHz(), "\(margin.points.prefix(3))")
    }

    func testNoiseOverTheBassLosesOnlyTheBass() throws {
        let margin = margin(from: 30, noiseAt100Hz: -15, slope: -9)
        let from = try XCTUnwrap(margin.reliableFromHz())
        XCTAssertEqual(from, 68, accuracy: 6)
        XCTAssertTrue(margin.isUsable)
        XCTAssertNil(margin.raised(by: 30).reliableFromHz(), "louder is the cure")
        XCTAssertNil(margin.above(80).reliableFromHz())

        var quality = CaptureQuality()
        quality.noiseMargin = margin
        let verdict = MeasurementQualityAnalyzer.verdict(for: quality)
        XCTAssertTrue(verdict.isUsable)
        XCTAssertTrue(verdict.messages.first?.contains("uncorrected") ?? false)
    }

    func testNoiseOverTheMidrangeIsAFailure() {
        var quality = CaptureQuality()
        quality.noiseMargin = margin(noiseAt100Hz: -4, slope: -3)
        XCTAssertFalse(MeasurementQualityAnalyzer.verdict(for: quality).isUsable)
    }

    func testNothingAboveTheNoiseIsNotHeard() {
        let margin = margin(noiseAt100Hz: 5, slope: 0)
        XCTAssertFalse(margin.isHeard)
        XCTAssertFalse(margin.isUsable)
    }

    func testASubwooferIsJudgedOnItsOwnRange() throws {
        let margin = margin(from: 25, noiseAt100Hz: -40, isSubwoofer: true, to: 120)
        XCTAssertTrue(margin.isUsable)
        XCTAssertEqual(try XCTUnwrap(margin.points.last).hz, 145, accuracy: 15)
    }

    func testASilentMicrophoneIsNamedAsOne() throws {
        let quality = MeasurementQualityAnalyzer.analyze(
            recording: [Float](repeating: 0, count: 48000), sweep: try sweepSpec(),
            captureSampleRate: sampleRate)
        XCTAssertTrue(quality.isSilent)
        XCTAssertTrue(MeasurementQualityAnalyzer.verdict(for: quality).messages.first?
            .contains("muted") ?? false)
    }

    func testDropoutsAndUnderrunsAreFailuresNotWarnings() {
        var dropped = CaptureQuality()
        dropped.captureDropouts = 2
        XCTAssertFalse(MeasurementQualityAnalyzer.verdict(for: dropped).isUsable)

        var underran = CaptureQuality()
        underran.playbackUnderruns = 1
        let verdict = MeasurementQualityAnalyzer.verdict(for: underran)
        XCTAssertFalse(verdict.isUsable)
        // The reason matters: the sweep that reached the speaker was not the
        // one the analysis deconvolved against.
        XCTAssertTrue(verdict.messages.contains { $0.contains("measured against") },
                      "\(verdict.messages)")
    }

    func testDeviceClippingIsAFailure() {
        var quality = CaptureQuality()
        quality.deviceClipped = true
        XCTAssertFalse(MeasurementQualityAnalyzer.verdict(for: quality).isUsable)
    }

    func testMissingCalibrationWarnsWithoutRejecting() {
        var quality = CaptureQuality()
        quality.hasCalibration = false
        quality.calibrationCoversRange = false

        let verdict = MeasurementQualityAnalyzer.verdict(for: quality)
        XCTAssertTrue(verdict.isUsable)
        XCTAssertTrue(verdict.messages.contains { $0.lowercased().contains("calibration") })
    }

    func testPerfectCaptureProducesNoMessages() {
        var quality = CaptureQuality()
        quality.peakDbfs = -12
        quality.completeness = 1
        XCTAssertEqual(MeasurementQualityAnalyzer.verdict(for: quality), .pass)
    }

    func testFailuresSuppressWarningsSoTheCauseIsClear() {
        // With several things wrong at once, listing warnings alongside the
        // blocking cause buries it.
        var quality = CaptureQuality()
        quality.clippedSampleCount = 10
        quality.hasCalibration = false

        let verdict = MeasurementQualityAnalyzer.verdict(for: quality)
        XCTAssertFalse(verdict.isUsable)
        XCTAssertFalse(verdict.messages.contains { $0.lowercased().contains("calibration") })
    }
}
