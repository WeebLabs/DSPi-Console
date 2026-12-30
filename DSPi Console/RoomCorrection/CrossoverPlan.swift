import Foundation

/// What the wizard does about the crossover between speakers and subwoofer.
enum CrossoverChoice: Equatable {
    /// Leave every output's crossover as it is, including having none.
    case keep
    /// 4th-order Linkwitz-Riley at one frequency: high-pass on the speakers,
    /// low-pass on the subwoofers.
    case set(hz: Double)
}

/// Everything room correction needs to know about crossovers, as pure functions
/// over a bank of crossover bands.
///
/// A crossover's effect is known exactly, so a response measured without one
/// can be predicted with it, and one measured through it can have it removed.
enum CrossoverPlan {

    /// A high-pass at or above this is protecting a tweeter or midrange driver
    /// rather than handing bass to a subwoofer, and is never switched off.
    static let protectiveCornerHz = 250.0

    /// How far past its crossover a channel is still corrected. It remains
    /// audible there, summing with whatever takes over.
    static let marginOctaves = 0.5

    /// Deepest crossover attenuation undone. Beyond this the measurement is
    /// mostly noise, and lifting it would turn that noise into a correction.
    static let removableDb = 15.0

    private static func active(_ bands: [FilterParams], lowPass: Bool) -> [FilterParams] {
        bands.filter { $0.type.isCrossover && !$0.bypass
                       && $0.type.crossoverIsLowPass == lowPass }
    }

    static func highPassHz(_ bands: [FilterParams]) -> Double? {
        active(bands, lowPass: false).map { Double($0.freq) }.max()
    }

    static func lowPassHz(_ bands: [FilterParams]) -> Double? {
        active(bands, lowPass: true).map { Double($0.freq) }.min()
    }

    static func protectsADriver(_ bands: [FilterParams]) -> Bool {
        (highPassHz(bands) ?? 0) >= protectiveCornerHz
    }

    /// The range worth correcting on a channel that plays through these bands.
    static func correctedRange(_ bands: [FilterParams]) -> ClosedRange<Double> {
        let margin = pow(2, marginOctaves)
        let low = highPassHz(bands).map { $0 / margin } ?? 10
        let high = lowPassHz(bands).map { $0 * margin } ?? 24000
        // A band-pass set up backwards passes nothing. Correct it as if it were
        // not there rather than trap on an inverted range.
        guard low < high else { return 10...24000 }
        // Steep slopes run out of level before the margin does.
        return ChannelLevels.intersection([low...high, recoverableRange(bands)])
            ?? low...high
    }

    /// Where these bands attenuate little enough to be undone.
    static func recoverableRange(_ bands: [FilterParams]) -> ClosedRange<Double> {
        let live = audible(bands)
        guard !live.isEmpty else { return 10...24000 }
        let passed = stride(from: log2(10.0), through: log2(24000.0), by: 1.0 / 48)
            .map { pow(2, $0) }
            .filter { Double(DSPMath.responseAt(freq: Float($0), filters: live))
                        >= -removableDb }
        guard let low = passed.first, let high = passed.last, low < high else {
            return 10...24000
        }
        return low...high
    }

    /// The bands the device is running. `active` only hides a band from the
    /// main window's graph, so a hidden one still counts.
    private static func audible(_ bands: [FilterParams]) -> [FilterParams] {
        bands.filter { $0.type.isCrossover && !$0.bypass }.map {
            var band = $0
            band.active = true
            return band
        }
    }

    /// The crossover's response, no deeper than can be undone. Pass a deeper
    /// `limitDb` to draw the slope rather than to take it back out.
    static func responseDb(_ bands: [FilterParams], frequencies: [Double],
                           limitDb: Double = removableDb) -> [Double] {
        let live = audible(bands)
        guard !live.isEmpty else { return [Double](repeating: 0, count: frequencies.count) }
        return frequencies.map {
            max(-limitDb, Double(DSPMath.responseAt(freq: Float($0), filters: live)))
        }
    }

    /// The bank with one side of its crossover replaced, or nil when there is
    /// no slot for it. The other side stays, so a subwoofer keeps the high-pass
    /// that protects it from the lowest octave.
    static func replacing(_ bands: [FilterParams], lowPass: Bool,
                          hz: Double) -> [FilterParams]? {
        var result = bands
        for index in result.indices
        where result[index].type.isCrossover && result[index].type.crossoverIsLowPass == lowPass {
            result[index] = FilterParams()
        }
        guard let free = result.firstIndex(where: { $0.type == .flat }) else { return nil }
        var band = FilterParams()
        band.type = lowPass ? .lr4_lp : .lr4_hp
        band.freq = Float(hz)
        result[free] = band
        return result
    }

    // MARK: - Suggesting a frequency

    struct Suggestion: Equatable {
        let hz: Double
        /// Lowest frequency every speaker still plays properly.
        let speakersReachHz: Double
        /// Highest frequency every subwoofer still plays properly.
        let subwoofersReachHz: Double
        /// True when neither covers the range between them well.
        let leavesAGap: Bool
    }

    /// Half an octave above where the weakest speaker gives out, and no lower
    /// than 80 Hz, so the speakers are spared the bass they struggle with.
    static func suggest(speakers: [(db: [Double], sweptFromHz: Double)],
                        subwoofers: [[Double]],
                        frequencies: [Double]) -> Suggestion? {
        let lows = speakers.compactMap {
            lowLimit($0.db, frequencies: frequencies, sweptFromHz: $0.sweptFromHz) }
        let highs = subwoofers.compactMap { highLimit($0, frequencies: frequencies) }
        guard let low = lows.max(), let high = highs.min() else { return nil }

        let wanted = max(80, low * pow(2, marginOctaves))
        // Above about 150 Hz the ear can tell where the subwoofer is.
        let ceiling = min(150, high / 1.2)
        let hz = max(40, (min(wanted, ceiling) / 5).rounded() * 5)
        return Suggestion(hz: hz, speakersReachHz: low, subwoofersReachHz: high,
                          leavesAGap: low > high || wanted > ceiling * 1.05)
    }

    /// The range a subwoofer is worth correcting over.
    ///
    /// The core judges a speaker's range against its midrange, which a
    /// subwoofer does not have, so its range is found here instead.
    static func subwooferRange(_ db: [Double],
                               frequencies: [Double]) -> ClosedRange<Double>? {
        guard db.count == frequencies.count, !db.isEmpty,
              let high = highLimit(db, frequencies: frequencies) else { return nil }
        let floor = ChannelLevels.level(db, frequencies: frequencies, band: 35...80) - 6
        let low = lastPlayed(db, frequencies, floor: floor,
                             walking: frequencies.reversed().filter { $0 <= 60 }) ?? 60
        return low < high ? low...high : nil
    }

    /// Where a response falls 6 dB below its midrange, going down from 200 Hz.
    static func lowLimit(_ db: [Double], frequencies: [Double],
                         sweptFromHz: Double) -> Double? {
        guard db.count == frequencies.count, !db.isEmpty else { return nil }
        let floor = ChannelLevels.level(db, frequencies: frequencies,
                                        band: ChannelLevels.midrangeHz) - 6
        return lastPlayed(db, frequencies, floor: floor,
                          walking: frequencies.reversed().filter {
                              $0 <= 200 && $0 >= sweptFromHz }) ?? 200
    }

    /// Where a subwoofer falls 6 dB below its own middle, going up from 60 Hz.
    static func highLimit(_ db: [Double], frequencies: [Double]) -> Double? {
        guard db.count == frequencies.count, !db.isEmpty else { return nil }
        let floor = ChannelLevels.level(db, frequencies: frequencies, band: 35...80) - 6
        return lastPlayed(db, frequencies, floor: floor,
                          walking: frequencies.filter { $0 >= 60 && $0 <= 400 }) ?? 60
    }

    /// The last frequency above the floor before the response stays below it for
    /// half an octave. A dip the room makes comes back; a roll-off does not.
    private static func lastPlayed(_ db: [Double], _ frequencies: [Double],
                                   floor: Double, walking: [Double]) -> Double? {
        var limit: Double?
        for hz in walking {
            if smoothed(db, frequencies, at: hz) >= floor {
                limit = hz
            } else if abs(log2(hz / (limit ?? walking[0]))) > 0.5 {
                break
            }
        }
        return limit
    }

    /// Two-thirds of an octave: wide enough that one room mode is not mistaken
    /// for the end of a speaker's range.
    private static func smoothed(_ db: [Double], _ frequencies: [Double],
                                 at hz: Double) -> Double {
        let reach = pow(2, 1.0 / 3)
        return ChannelLevels.level(db, frequencies: frequencies,
                                   band: (hz / reach)...(hz * reach))
    }
}
