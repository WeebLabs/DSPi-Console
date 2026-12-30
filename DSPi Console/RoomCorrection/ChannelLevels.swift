import Foundation

/// One measured and corrected channel, as level matching sees it.
struct LevelledChannel {
    let speakerIndex: Int
    let isSubwoofer: Bool
    /// Average over the microphone positions, with the gain of the digital path
    /// it was measured through removed.
    let measuredDb: [Double]
    /// The designed correction, trim included.
    let correctionDb: [Double]
    /// Where the channel both plays and is corrected.
    let usableHz: ClosedRange<Double>
    /// Gain from the program signal to the speaker before the correction is
    /// applied: the destination's own gain plus the matrix route feeding it.
    let playbackGainDb: Double
    /// Inputs that reach this channel. Subwoofers that share one play together.
    let feeds: Set<Int>
}

extension LevelledChannel {
    /// Roughly how filters would leave this channel, before any are designed.
    ///
    /// Following the target without boost means coming down to the weakest part
    /// of the range, which costs a subwoofer far more than a speaker. Against
    /// real fits this reads about 3 dB too kindly and hardly ever too harshly.
    func flattened(to shapeDb: [Double], frequencies: [Double]) -> LevelledChannel {
        guard measuredDb.count == frequencies.count, shapeDb.count == frequencies.count else {
            return self
        }
        let error = zip(measuredDb, shapeDb).map(-)
        // The top octave falls away on most speakers and is not lifted back.
        let range = usableHz.lowerBound...max(usableHz.lowerBound,
                                              min(usableHz.upperBound, 10000))
        let sixth = pow(2, 1.0 / 6)
        // A third of an octave at a time, so a narrow null does not count.
        let weakest = frequencies.filter(range.contains).map {
            ChannelLevels.level(error, frequencies: frequencies, band: $0 / sixth...$0 * sixth)
        }.min() ?? 0
        return LevelledChannel(
            speakerIndex: speakerIndex, isSubwoofer: isSubwoofer, measuredDb: measuredDb,
            correctionDb: error.map { min(0, weakest - $0) }, usableHz: usableHz,
            playbackGainDb: playbackGainDb, feeds: feeds)
    }
}

/// The gain that makes every corrected channel play equally loud.
///
/// Worked out from the correction sweeps themselves, so it covers every
/// microphone position and includes exactly what the filters do. Channels are
/// only ever compared at frequencies they both play, where the microphone's own
/// response cancels and no calibration file is needed: speakers in the
/// midrange, a subwoofer where it overlaps the speakers. That overlap is only
/// trustworthy after correction, with the room's modes flattened.
///
/// See `Documentation/room_correction_level_calibration.md`.
struct ChannelLevels: Equatable {

    enum Basis: Equatable {
        /// Compared with the other speakers in the midrange.
        case midrange
        /// A subwoofer compared with the speakers where both play.
        case overlap(ClosedRange<Double>)
        /// No shared frequencies, so bass was compared with midrange and the
        /// microphone's own response is part of the answer.
        case acrossBands
        /// The balance the user already had was kept.
        case preserved
    }

    struct Setting: Identifiable, Equatable {
        let speakerIndex: Int
        let isSubwoofer: Bool
        /// Added to the destination gain on top of the correction's trim.
        /// Never positive, so the correction's peak stays under its ceiling.
        let matchDb: Double
        /// The same for a flat bank, making bypass as loud as the correction.
        let bypassDb: Double
        /// The band its loudness was judged over, reused by verification.
        let bandHz: ClosedRange<Double>
        let basis: Basis

        var id: Int { speakerIndex }
    }

    /// A speaker or subwoofer holding the others back.
    struct QuietSpeaker: Identifiable, Equatable {
        let speakerIndex: Int
        let deficitDb: Double
        var id: Int { speakerIndex }
    }

    let settings: [Setting]
    let quiet: [QuietSpeaker]
    /// The most any speaker was turned down to meet the quietest channel.
    let outputLostDb: Double

    /// Above the room's modes and below where directivity takes over, so the
    /// reading barely depends on exactly where the microphone stands.
    static let midrangeHz: ClosedRange<Double> = 200...4000
    /// How far below the others a channel may sit before turning up its
    /// amplifier is worth the user's time.
    static let quietByDb = 3.0
    /// Less shared range than this is too little to average over.
    static let minimumOverlapOctaves = 0.5
    /// Where a subwoofer may be compared with a speaker.
    static let overlapSearchHz: ClosedRange<Double> = 30...250

    func setting(for speaker: Int) -> Setting? {
        settings.first { $0.speakerIndex == speaker }
    }

    // MARK: - Working it out

    /// `shapeDb` is the target curve every channel shares. Levels are taken
    /// relative to it, so a subwoofer lands at the bass level the target asks
    /// for rather than at the midrange's.
    init(channels: [LevelledChannel],
         shapeDb: [Double],
         frequencies: [Double],
         subwooferOffsetDb: Double = 0,
         matching: Bool = true) {
        let usable = channels.filter {
            $0.measuredDb.count == frequencies.count
                && $0.correctionDb.count == frequencies.count
                && shapeDb.count == frequencies.count
        }

        func corrected(_ c: LevelledChannel, _ band: ClosedRange<Double>) -> Double {
            Self.level(zip(c.measuredDb, c.correctionDb).map(+), relativeTo: shapeDb,
                       frequencies: frequencies, band: band)
        }
        /// What the correction does to the channel's loudness, trim included.
        func change(_ c: LevelledChannel, _ band: ClosedRange<Double>) -> Double {
            corrected(c, band) - Self.level(c.measuredDb, relativeTo: shapeDb,
                                            frequencies: frequencies, band: band)
        }

        let speakers = usable.filter { !$0.isSubwoofer }
        let subs = usable.filter(\.isSubwoofer)
        var built: [Setting] = []

        guard matching else {
            // Each channel's cuts remove a different amount of level. Bringing
            // them all to the deepest keeps the balance the user already had.
            let changes = usable.map { change($0, Self.band(of: $0)) }
            let deepest = changes.min() ?? 0
            settings = zip(usable, changes).map { channel, change in
                Setting(speakerIndex: channel.speakerIndex,
                        isSubwoofer: channel.isSubwoofer,
                        matchDb: deepest - change, bypassDb: deepest,
                        bandHz: Self.band(of: channel),
                        basis: .preserved)
            }.sorted { $0.speakerIndex < $1.speakerIndex }
            quiet = []
            outputLostDb = 0
            return
        }

        // Everything comes down to the quietest. Turning a channel up instead
        // would push its correction past the ceiling the fit kept it under.
        let playing = speakers.map { corrected($0, Self.band(of: $0)) + $0.playbackGainDb }
        let common = playing.min() ?? 0
        for (speaker, level) in zip(speakers, playing) {
            let band = Self.band(of: speaker)
            let match = common - level
            built.append(Setting(speakerIndex: speaker.speakerIndex, isSubwoofer: false,
                                 matchDb: match, bypassDb: match + change(speaker, band),
                                 bandHz: band, basis: .midrange))
        }
        let levels = Dictionary(uniqueKeysWithValues:
            zip(speakers.map(\.speakerIndex), playing))
        var held = Self.quietSpeakers(levels)
        var lost = (playing.max() ?? 0) - common

        // Subwoofers are matched to each other over the range they share, then
        // moved together to meet the speakers.
        if let shared = Self.intersection(subs.map(\.usableHz)) ?? subs.first?.usableHz {
            func bandForOwn(_ sub: LevelledChannel) -> ClosedRange<Double> {
                Self.intersection([shared, sub.usableHz]) ?? sub.usableHz
            }
            let own = subs.map { corrected($0, bandForOwn($0)) + $0.playbackGainDb }

            var basis = Basis.acrossBands
            var reference = common
            let feeds = subs.reduce(into: Set<Int>()) { $0.formUnion($1.feeds) }
            let related = speakers.filter { !$0.feeds.isDisjoint(with: feeds) }
            var gaps: [Double] = []
            var spans: [ClosedRange<Double>] = []
            for speaker in related.isEmpty ? speakers : related {
                guard let overlap = Self.intersection([speaker.usableHz, shared,
                                                       Self.overlapSearchHz]),
                      Self.octaves(overlap) >= Self.minimumOverlapOctaves,
                      let match = built.first(where: {
                          $0.speakerIndex == speaker.speakerIndex })?.matchDb
                else { continue }
                let speakerLevel = corrected(speaker, overlap)
                    + speaker.playbackGainDb + match
                let subLevels = zip(subs, own).map {
                    corrected($0, overlap) + $0.playbackGainDb - $1
                }
                gaps.append(speakerLevel - subLevels.reduce(0, +) / Double(subLevels.count))
                spans.append(overlap)
            }
            if !gaps.isEmpty {
                reference = gaps.reduce(0, +) / Double(gaps.count)
                basis = .overlap(Self.intersection(spans) ?? spans[0])
            }

            var wanted: [Double]
            if speakers.isEmpty {
                basis = .midrange
                let quietest = own.min() ?? 0
                wanted = own.map { quietest - $0 }
                held = Self.quietSpeakers(Dictionary(uniqueKeysWithValues:
                    zip(subs.map(\.speakerIndex), own)))
            } else {
                wanted = zip(subs, own).map { sub, own in
                    // Bass wavelengths are longer than the room, so subwoofers
                    // playing the same signal add in phase: 6 dB for a pair.
                    let together = sub.feeds.map { feed in
                        subs.filter { $0.feeds.contains(feed) }.count
                    }.max() ?? 1
                    return reference - own - 20 * log10(Double(max(1, together)))
                }
                // Judged against the speakers that are not quiet themselves, so
                // turning up everything named at once is enough.
                let typical = levels.filter { level in
                    !held.contains { $0.speakerIndex == level.key }
                }.values.min() ?? common
                held += zip(subs, wanted).compactMap { sub, want in
                    let deficit = want + typical - common
                    return deficit > Self.quietByDb
                        ? QuietSpeaker(speakerIndex: sub.speakerIndex, deficitDb: deficit) : nil
                }
                wanted = wanted.map { $0 + subwooferOffsetDb }
            }

            // A subwoofer that cannot reach the speakers brings them down to
            // it. Lost volume can be turned back up; thin bass cannot.
            let excess = max(0, wanted.max() ?? 0)
            built = built.map {
                Setting(speakerIndex: $0.speakerIndex, isSubwoofer: false,
                        matchDb: $0.matchDb - excess, bypassDb: $0.bypassDb - excess,
                        bandHz: $0.bandHz, basis: $0.basis)
            }
            if !speakers.isEmpty { lost += excess }
            for (sub, want) in zip(subs, wanted) {
                let band = sub.usableHz
                let match = want - excess
                built.append(Setting(speakerIndex: sub.speakerIndex, isSubwoofer: true,
                                     matchDb: match, bypassDb: match + change(sub, band),
                                     bandHz: band, basis: basis))
            }
        }

        settings = built.sorted { $0.speakerIndex < $1.speakerIndex }
        quiet = held.sorted { ($0.deficitDb, $1.speakerIndex) > ($1.deficitDb, $0.speakerIndex) }
        outputLostDb = lost
    }

    // MARK: - Pieces

    /// Speakers well below the rest, the quietest first.
    ///
    /// Against the lower median of the others, so one loud speaker does not
    /// make every other one look quiet.
    static func quietSpeakers(_ levels: [Int: Double]) -> [QuietSpeaker] {
        levels.compactMap { speaker, level -> QuietSpeaker? in
            let others = levels.filter { $0.key != speaker }.map(\.value).sorted()
            guard !others.isEmpty else { return nil }
            let deficit = others[(others.count - 1) / 2] - level
            return deficit > quietByDb
                ? QuietSpeaker(speakerIndex: speaker, deficitDb: deficit) : nil
        }
        .sorted { ($0.deficitDb, $1.speakerIndex) > ($1.deficitDb, $0.speakerIndex) }
    }

    /// Mean power over a band, each octave counting the same. `frequencies` is
    /// ascending and evenly spaced in octaves.
    static func level(_ db: [Double], relativeTo shape: [Double]? = nil,
                      frequencies: [Double], band: ClosedRange<Double>) -> Double {
        var power = 0.0
        var count = 0
        // Found by halving: this runs for every step along a curve when looking
        // for where a speaker gives out.
        var start = 0
        var end = min(frequencies.count, db.count)
        let last = end
        while start < end {
            let middle = (start + end) / 2
            if frequencies[middle] < band.lowerBound { start = middle + 1 } else { end = middle }
        }
        for index in start..<max(start, last) {
            guard frequencies[index] <= band.upperBound else { break }
            power += pow(10, (db[index] - (shape?[index] ?? 0)) / 10)
            count += 1
        }
        return count > 0 ? 10 * log10(power / Double(count)) : 0
    }

    /// The band one channel's own loudness is judged over.
    static func band(of channel: LevelledChannel) -> ClosedRange<Double> {
        channel.isSubwoofer ? channel.usableHz : speakerBand(within: channel.usableHz)
    }

    /// The midrange, or for a driver that plays little of it, the two octaves
    /// of its own range nearest to it.
    static func speakerBand(within usable: ClosedRange<Double>) -> ClosedRange<Double> {
        if let shared = intersection([usable, midrangeHz]), octaves(shared) >= 1 {
            return shared
        }
        return usable.upperBound > midrangeHz.upperBound
            ? usable.lowerBound...min(usable.upperBound, usable.lowerBound * 4)
            : max(usable.lowerBound, usable.upperBound / 4)...usable.upperBound
    }

    static func intersection(_ ranges: [ClosedRange<Double>]) -> ClosedRange<Double>? {
        guard let low = ranges.map(\.lowerBound).max(),
              let high = ranges.map(\.upperBound).min(), low < high else { return nil }
        return low...high
    }

    static func octaves(_ range: ClosedRange<Double>) -> Double {
        log2(range.upperBound / range.lowerBound)
    }
}
