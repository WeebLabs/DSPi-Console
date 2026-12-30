import AudioToolbox
import CoreAudio
import XCTest
@testable import DSPi_Console

/// How loud a sweep has to be, and what is left for the user to do about it.
///
/// Driven by a simulated channel: a level at the microphone, a noise over its
/// response, and a point below which the speaker plays nothing.
@MainActor
final class LevelCheckControllerTests: XCTestCase {

    private let microphone = AudioDeviceInfo(id: 1, uid: "mic", name: "UMIK-1",
                                             inputChannels: 1, outputChannels: 0,
                                             nominalSampleRate: 48000,
                                             supportedSampleRates: [48000])

    /// One amplifier, speaker and room.
    private struct Channel {
        /// Response over noise at 1 kHz, for a one-second sweep at 0 dBFS.
        var snrDb = 70.0
        /// How much worse that gets for each octave down.
        var slope = 8.0
        /// Recorded peak for a sweep at 0 dBFS.
        var peakDbfs = -6.0
        var playsFrom = 50.0
        var isConnected = true

        func quality(_ played: SweepSetting) -> CaptureQuality {
            var quality = CaptureQuality()
            quality.peakDbfs = min(0, max(-70, played.levelDbfs + peakDbfs))
            if played.levelDbfs + peakDbfs >= 0 { quality.clippedSampleCount = 100 }
            let frequencies = RoomCorrectionCore.Grid.display.frequencies
            let gain = played.levelDbfs + 10 * log10(played.seconds)
            let noise = frequencies.map { -snrDb - gain + slope * max(0, log2(1000 / $0)) }
            let response = frequencies.enumerated().map { index, hz -> Double in
                let speaker = isConnected ? -24 * max(0, log2(playsFrom / hz)) : -200
                return 10 * log10(pow(10, speaker / 10) + pow(10, noise[index] / 10))
            }
            quality.noiseMargin = NoiseMargin(responseDb: response, noiseDb: noise,
                                              frequencies: frequencies, sweptHz: 10...21600,
                                              isSubwoofer: false)
            return quality
        }

        func worst(_ setting: SweepSetting) -> Double {
            quality(setting).noiseMargin?.worst?.snrDb ?? -.infinity
        }
    }

    private func plan(_ speaker: Int) throws -> MeasurementSession.SpeakerPlan {
        MeasurementSession.SpeakerPlan(
            speakerIndex: speaker, playbackChannel: speaker,
            sweep: try RoomCorrectionCore.SweepSpec(sampleRateHz: 48000, role: .fullRange),
            role: .fullRange)
    }

    /// Runs the check and returns every setting it played.
    @discardableResult
    private func check(_ controller: LevelCheckController,
                       _ channels: [Channel]) async throws -> [Int: [SweepSetting]] {
        var played: [Int: [SweepSetting]] = [:]
        try await controller.check(try channels.indices.map(plan), microphone: microphone,
                                   usualSeconds: 8) { plan in
            played[plan.speakerIndex, default: []].append(plan.setting)
            return channels[plan.speakerIndex].quality(plan.setting)
        }
        return played
    }

    // MARK: - Finding a level

    func testAQuietRoomIsMeasuredQuietly() async throws {
        let controller = LevelCheckController()
        let channel = Channel(snrDb: 90)
        let played = try await check(controller, [channel])
        let finding = try XCTUnwrap(controller.findings[0])
        XCTAssertNil(finding.problem)
        XCTAssertLessThan(finding.setting.levelDbfs, -30)
        XCTAssertEqual(finding.setting.seconds, 8)
        XCTAssertEqual(played[0]?.count, 1, "nothing more to find out")
    }

    func testTheLevelIsNoHigherThanAccuracyNeeds() async throws {
        for snr in stride(from: 45.0, through: 85, by: 5) {
            let controller = LevelCheckController()
            let channel = Channel(snrDb: snr)
            try await check(controller, [channel])
            let finding = try XCTUnwrap(controller.findings[0])
            let worst = channel.quality(finding.setting).noiseMargin?
                .above(finding.playsFromHz).worst?.snrDb ?? 0
            if finding.setting.levelDbfs > -39 { XCTAssertLessThan(worst, 17, "\(snr)") }
            if finding.problem == nil { XCTAssertGreaterThan(worst, 9, "\(snr)") }
            if finding.setting.levelDbfs > LevelPlanner.comfortableDbfs + 0.1 {
                XCTAssertEqual(finding.setting.seconds, 16, "longer before louder")
            }
            XCTAssertLessThanOrEqual(finding.setting.levelDbfs, LevelPlanner.loudestDbfs)
        }
    }

    func testItStartsQuietlyAndNeverJumps() async throws {
        // An unknown amplifier could be turned all the way up.
        let controller = LevelCheckController()
        let played = try await check(controller, [Channel(snrDb: 30), Channel(snrDb: 85)])
        for levels in played.values.map({ $0.map(\.levelDbfs) }) {
            XCTAssertEqual(levels[0], LevelPlanner.firstDbfs)
            for (before, after) in zip(levels, levels.dropFirst()) {
                XCTAssertLessThanOrEqual(after - before, 12.01)
            }
        }
    }

    func testTheEndOfTheSpeakersRangeIsNotMistakenForNoise() async throws {
        // Rumble hides everything below 80 Hz, where this speaker plays nothing.
        // There is nothing for anyone to do about that.
        let controller = LevelCheckController()
        try await check(controller, [Channel(snrDb: 78, slope: 10, playsFrom: 90)])
        let finding = try XCTUnwrap(controller.findings[0])
        XCTAssertNil(finding.problem)
        XCTAssertEqual(finding.playsFromHz, 76, accuracy: 10)
    }

    func testALoudAmplifierIsTurnedDownRatherThanReported() async throws {
        let controller = LevelCheckController()
        try await check(controller, [Channel(snrDb: 130, peakDbfs: 44)])
        let finding = try XCTUnwrap(controller.findings[0])
        XCTAssertNil(finding.problem)
        XCTAssertLessThan(finding.setting.levelDbfs, -44)
    }

    // MARK: - What only the user can put right

    func testARoomTooNoisySaysHowMuchMoreVolume() async throws {
        let controller = LevelCheckController()
        let channel = Channel(snrDb: 40, peakDbfs: -30, playsFrom: 45)
        try await check(controller, [channel])
        let finding = try XCTUnwrap(controller.findings[0])
        XCTAssertEqual(finding.setting, SweepSetting(levelDbfs: -12, seconds: 16))
        guard case .noisy(let hz, let volume?) = finding.problem else {
            return XCTFail("\(String(describing: finding.problem))")
        }
        XCTAssertEqual(hz, 100, accuracy: 60)
        XCTAssertFalse(try XCTUnwrap(finding.problem).blocksMeasuring)

        // Doing as told has to be enough.
        var louder = channel
        louder.snrDb += volume.rounded(.up)
        try await check(controller, [louder])
        XCTAssertNil(controller.findings[0]?.problem)
    }

    func testVolumeIsNotSuggestedToAMicrophoneWithNoRoomForIt() async throws {
        let controller = LevelCheckController()
        try await check(controller, [Channel(snrDb: 40, peakDbfs: 12, playsFrom: 45)])
        guard case .noisy(_, nil) = controller.findings[0]?.problem else {
            return XCTFail("\(String(describing: controller.findings[0]))")
        }
    }

    func testAChannelNobodyHearsIsNamedAndTheRestStillChecked() async throws {
        let controller = LevelCheckController()
        try await check(controller, [Channel(isConnected: false), Channel()])
        XCTAssertEqual(controller.findings[0]?.problem, .notHeard)
        XCTAssertNil(controller.findings[1]?.problem)
        XCTAssertEqual(controller.unchecked([0, 1], microphone: microphone), [0],
                       "checked again once the amplifier is on")
    }

    func testASilentMicrophoneStopsTheCheckAtOnce() async throws {
        let controller = LevelCheckController()
        var plays = 0
        do {
            try await controller.check([try plan(0), try plan(1)], microphone: microphone,
                                       usualSeconds: 8) { _ in
                plays += 1
                var quality = CaptureQuality()
                quality.isSilent = true
                return quality
            }
            XCTFail("a muted microphone cannot set a level")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("muted"))
        }
        XCTAssertEqual(plays, 1, "nothing gets louder for a muted microphone")
        XCTAssertNil(controller.checking)
    }

    func testADropoutIsPlayedAgainAtTheSameLevel() async throws {
        let controller = LevelCheckController()
        var played: [Double] = []
        try await controller.check([try plan(0)], microphone: microphone,
                                   usualSeconds: 8) { plan in
            played.append(plan.setting.levelDbfs)
            var quality = Channel(snrDb: 90).quality(plan.setting)
            quality.captureDropouts = played.count == 1 ? 2 : 0
            return quality
        }
        XCTAssertEqual(played, [LevelPlanner.firstDbfs, LevelPlanner.firstDbfs])
        XCTAssertNil(controller.findings[0]?.problem)
    }

    func testEveryProblemSaysWhatToDo() {
        let problems: [LevelProblem] = [.notHeard, .tooLoud,
                                        .noisy(belowHz: 60, volumeDb: 4.2),
                                        .noisy(belowHz: 60, volumeDb: nil),
                                        .noisy(belowHz: .infinity, volumeDb: 20)]
        for problem in problems {
            let text = problem.explanation("Left")
            XCTAssertTrue(text.contains("Left"), text)
            XCTAssertTrue(text.contains("volume") || text.contains("uieten"), text)
            XCTAssertFalse(text.contains("inf"), text)
        }
    }

    // MARK: - Remembering

    func testAnotherMicrophoneStartsAfresh() async throws {
        let controller = LevelCheckController()
        try await check(controller, [Channel()])
        XCTAssertEqual(controller.unchecked([0], microphone: microphone), [])
        let other = AudioDeviceInfo(id: 3, uid: "other", name: "Other", inputChannels: 1,
                                    outputChannels: 0, nominalSampleRate: 48000,
                                    supportedSampleRates: [48000])
        XCTAssertEqual(controller.unchecked([0], microphone: other), [0])
    }

    func testARetryThatWorkedIsWhereTheNextPositionStarts() {
        let controller = LevelCheckController()
        controller.stub([0: .init(setting: SweepSetting(), problem: nil)])
        let louder = SweepSetting(levelDbfs: -15, seconds: 16)
        controller.adopt(louder, lostBelowHz: nil, for: 0)
        XCTAssertEqual(controller.setting(for: 0), louder)
        XCTAssertNil(controller.findings[0]?.problem)
        controller.adopt(louder, lostBelowHz: 45, for: 0)
        XCTAssertEqual(controller.findings[0]?.problem, .noisy(belowHz: 45, volumeDb: nil))
    }

    // MARK: - Playback that ends

    func testAPlaybackThatEndsMidBlockIsNotADropout() {
        // The regression that made the level check unusable: a buffer whose
        // length is not a multiple of the hardware block size ends on a short
        // final callback, which was counted as an underrun. Every playback ends
        // that way, so every level check reported a dropout.
        let backend = HALPlaybackBackend()
        let blockSize = 512
        // Deliberately not a multiple: two full blocks and a bit.
        let samples = [Float](repeating: 0.1, count: blockSize * 2 + 137)

        renderThrough(backend, samples: samples, blockSize: blockSize)

        XCTAssertEqual(backend.underrunCount, 0,
                       "running out of buffer at the end of playback is completion, "
                       + "not a dropout")
    }

    func testAnExactlyBlockAlignedPlaybackIsAlsoClean() {
        let backend = HALPlaybackBackend()
        let blockSize = 512
        renderThrough(backend,
                      samples: [Float](repeating: 0.1, count: blockSize * 3),
                      blockSize: blockSize)
        XCTAssertEqual(backend.underrunCount, 0)
    }

    /// Drives the render callback directly, without any audio hardware.
    ///
    /// Renders one block past the end, which is what really happens: the unit
    /// keeps calling until it is stopped.
    private func renderThrough(_ backend: HALPlaybackBackend,
                               samples: [Float], blockSize: Int) {
        backend.prepareForRenderTest(samples: samples, channelIndex: 0, channels: 2)

        var storage = [Float](repeating: 0, count: blockSize * 2)
        let blocks = samples.count / blockSize + 2
        for _ in 0..<blocks {
            storage.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                var list = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(list.unsafeMutablePointer) }
                for channel in 0..<2 {
                    list[channel] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(blockSize * 4),
                        mData: UnsafeMutableRawPointer(base + channel * blockSize))
                }
                backend.renderForTest(into: list, frames: blockSize)
            }
        }
    }

    // MARK: - Keeping the chain still

    /// A controller watching a microphone whose gain the test can move.
    private func watchedController(_ volume: @escaping () -> Float?) -> LevelCheckController {
        let sentry = MeasurementChainGuard()
        sentry.readVolume = { _ in volume() }
        sentry.readSampleRate = { _ in 48000 }
        return LevelCheckController(
            chainGuard: sentry,
            microphoneGain: MicrophoneGain(control: RecordingGainControl(
                read: { volume() ?? 0 }, write: { _ in })))
    }

    func testAGainChangeBetweenPositionsBlocksTheNextOne() {
        // Channels measured either side of a gain change are on different
        // scales, and matching from them would be confidently wrong.
        var volume: Float = 1
        let controller = watchedController { volume }
        XCTAssertNil(controller.chainProblem(before: microphone, hasMeasurements: false))
        XCTAssertNil(controller.chainProblem(after: microphone))

        volume = 0.6
        XCTAssertTrue(controller.chainProblem(before: microphone, hasMeasurements: true)?
            .contains("input gain") ?? false)

        volume = 1
        XCTAssertNil(controller.chainProblem(before: microphone, hasMeasurements: true),
                     "putting it back is enough")
    }

    func testAGainChangeDuringAPositionIsCaughtAfterwards() {
        var volume: Float = 1
        let controller = watchedController { volume }
        XCTAssertNil(controller.chainProblem(before: microphone, hasMeasurements: false))
        volume = 0.6
        XCTAssertNotNil(controller.chainProblem(after: microphone))
    }

    func testAGainChangeBeforeAnythingIsMeasuredIsTheNewBaseline() {
        var volume: Float = 1
        let controller = watchedController { volume }
        XCTAssertNil(controller.chainProblem(before: microphone, hasMeasurements: false))
        volume = 0.6
        XCTAssertNil(controller.chainProblem(before: microphone, hasMeasurements: false))
        XCTAssertNil(controller.chainProblem(after: microphone))
    }

    func testTheMicrophoneIsHeldBeforeTheChainBaselineIsTaken() {
        // Ordering hazard: taking the microphone to unity is itself a change to
        // the input gain. If the guard records the chain first, it reports our
        // own write as the drift it exists to catch and abandons the session
        // before a single sweep runs.
        var live: Float = 0.35
        let control = RecordingGainControl(read: { live }, write: { live = $0 })
        let sentry = MeasurementChainGuard()
        sentry.readVolume = { _ in live }
        sentry.readSampleRate = { _ in 48000 }

        let controller = LevelCheckController(
            chainGuard: sentry, microphoneGain: MicrophoneGain(control: control))
        XCTAssertNil(controller.chainProblem(before: microphone, hasMeasurements: false))

        XCTAssertEqual(controller.microphoneGainOutcome, .held(decibels: 0))
        XCTAssertEqual(sentry.baseline?.volume, 1.0,
                       "the baseline must be the held value, not the user's")
        XCTAssertNil(sentry.check(currentUID: microphone.uid),
                     "holding the microphone is not drift")
    }

    /// A microphone with a plain 0...1 control and no decibel scale, so unity
    /// is full scale.
    private struct RecordingGainControl: MicrophoneGainControl {
        let read: () -> Float
        let write: (Float) -> Void

        func hasVolume(_ device: AudioObjectID) -> Bool { true }
        func isVolumeSettable(_ device: AudioObjectID) -> Bool { true }
        func scalar(_ device: AudioObjectID) -> Float? { read() }
        func setScalar(_ device: AudioObjectID, _ value: Float) -> Bool {
            write(value)
            return true
        }
        func unityScalar(_ device: AudioObjectID) -> Float? { nil }
        func decibels(_ device: AudioObjectID, forScalar scalar: Float) -> Double? { 0 }
        func muted(_ device: AudioObjectID) -> Bool? { false }
        func setMuted(_ device: AudioObjectID, _ muted: Bool) -> Bool { true }
    }
}
