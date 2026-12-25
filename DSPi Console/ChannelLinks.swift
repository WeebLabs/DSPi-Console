import AppKit

// Channel links: the device makes linked channels share chosen settings, so a
// write to one member moves the rest.  This is Console's copy of that table and
// of the rules it needs to show the result at once.
// Rules: firmware Documentation/Features/channel_links_plan.md.

/// The settings a link can share.  Bit values are on the wire and in presets.
struct LinkSettings: OptionSet, Hashable {
    let rawValue: UInt8
    static let eq        = LinkSettings(rawValue: 0x01)
    static let crossover = LinkSettings(rawValue: 0x02)
    static let gain      = LinkSettings(rawValue: 0x04)   // input trim or output gain
    static let mute      = LinkSettings(rawValue: 0x08)
    static let delay     = LinkSettings(rawValue: 0x10)

    static let inputs: LinkSettings = [.eq, .gain]
    static let outputs: LinkSettings = [.eq, .crossover, .gain, .mute, .delay]
    /// These can move together and keep their differences.
    static let keepable: LinkSettings = [.gain, .delay]
    static let ordered: [LinkSettings] = [.eq, .crossover, .gain, .mute, .delay]

    func title(input: Bool) -> String {
        switch self {
        case .eq:        return "EQ"
        case .crossover: return "Crossover"
        case .gain:      return input ? "Preamp" : "Gain"
        case .mute:      return "Mute"
        case .delay:     return "Delay"
        default:         return ""
        }
    }

    /// "EQ, crossover and gain", for a sentence.
    func list(input: Bool) -> String {
        let names = Self.ordered.filter(contains).map { $0 == .eq ? "EQ" : $0.title(input: input).lowercased() }
        return ListFormatter.localizedString(byJoining: names)
    }
}

/// One LINK.ENTRY record.  Channels are the device's own numbering, inputs first,
/// which is also this app's EQ channel numbering.
struct ChannelLink: Equatable {
    static let size = 24, nameSize = 16
    static let allBands: UInt16 = 0x0FFF
    /// The bands this app shows; the device has two more.
    static let shownBands = 10

    var channels: UInt16 = 0
    var settings: LinkSettings = []
    var keep: LinkSettings = []
    var eqBands: UInt16 = 0
    var name = ""

    var isActive: Bool { channels != 0 }
    /// Settings every member holds the same value of.
    var identical: LinkSettings { settings.subtracting(keep) }
    var list: [Int] { csTargetList(channels) }

    init() {}

    init?(_ data: Data, at offset: Int = 0) {
        guard data.count >= offset + Self.size else { return nil }
        let b = [UInt8](data.dropFirst(offset).prefix(Self.size))
        channels = UInt16(b[0]) | UInt16(b[1]) << 8
        settings = LinkSettings(rawValue: b[2])
        keep = LinkSettings(rawValue: b[3])
        eqBands = UInt16(b[4]) | UInt16(b[5]) << 8
        name = String(decoding: b[8...].prefix { $0 != 0 }, as: UTF8.self)
    }

    var wire: Data {
        var d = Data([UInt8(channels & 0xFF), UInt8(channels >> 8), settings.rawValue, keep.rawValue,
                      UInt8(eqBands & 0xFF), UInt8(eqBands >> 8), 0, 0])
        let bytes = Array(csTruncated(name, bytes: Self.nameSize - 1).utf8)
        d.append(contentsOf: bytes)
        d.append(contentsOf: [UInt8](repeating: 0, count: Self.nameSize - bytes.count))
        return d
    }

    func shares(_ setting: LinkSettings, band: Int = 0) -> Bool {
        settings.contains(setting) && (setting != .eq || eqBands & (1 << UInt16(band)) != 0)
    }

    /// Turns one shown band on or off.  The two bands the app does not show are
    /// linked only while all the others are.
    mutating func setBand(_ band: Int, _ on: Bool) {
        if on { eqBands |= 1 << UInt16(band) } else { eqBands &= ~(1 << UInt16(band)) }
        let shown: UInt16 = (1 << UInt16(Self.shownBands)) - 1
        eqBands = eqBands & shown == shown ? Self.allBands : eqBands & shown
        if eqBands == 0 { settings.remove(.eq) } else { settings.insert(.eq) }
    }

    /// Drops what a record may not carry, and empties one that shares nothing.
    mutating func tidy() {
        if !settings.contains(.eq) { eqBands = 0 }
        if eqBands == 0 { settings.remove(.eq) }
        keep.formIntersection(settings.intersection(.keepable))
        if settings.isEmpty || channels.nonzeroBitCount < 2 { self = ChannelLink() }
    }
}

/// The device's 12 links and the one rule across them: a setting on a channel,
/// or one EQ band on it, belongs to a single link.
struct ChannelLinkTable: Equatable {
    static let count = 12
    private(set) var links = [ChannelLink](repeating: ChannelLink(), count: count)

    init() {}
    init(_ links: [ChannelLink]) {
        for (i, link) in links.prefix(Self.count).enumerated() { self.links[i] = link }
    }

    subscript(_ index: Int) -> ChannelLink {
        get { links.indices.contains(index) ? links[index] : ChannelLink() }
        set { if links.indices.contains(index) { links[index] = newValue } }
    }

    var active: [Int] { links.indices.filter { links[$0].isActive } }
    var freeIndex: Int? { links.firstIndex { !$0.isActive } }

    func holding(_ channel: Int) -> [Int] { active.filter { links[$0].channels & csTargetMask([channel]) != 0 } }

    /// The link that shares `setting` on `channel`, if any.
    func link(for setting: LinkSettings, band: Int = 0, channel: Int) -> ChannelLink? {
        holding(channel).map { links[$0] }.first { $0.shares(setting, band: band) }
    }

    /// Channels that share `setting` with `channel`, itself included.
    func members(_ channel: Int, _ setting: LinkSettings, band: Int = 0) -> UInt16 {
        link(for: setting, band: band, channel: channel)?.channels ?? csTargetMask([channel])
    }

    /// Every channel linked with `channel` in any way.
    func partners(of channel: Int) -> UInt16 {
        holding(channel).reduce(0) { $0 | links[$1].channels } & ~csTargetMask([channel])
    }

    /// What `link`, stored at `index`, would take from the others.
    func conflicts(_ link: ChannelLink, at index: Int) -> (settings: LinkSettings, links: [Int]) {
        var settings: LinkSettings = [], owners: [Int] = []
        for i in active where i != index && links[i].channels & link.channels != 0 {
            var shared = links[i].settings.intersection(link.settings).subtracting(.eq)
            if links[i].eqBands & link.eqBands != 0 { shared.insert(.eq) }
            if !shared.isEmpty { owners.append(i) }
            settings.formUnion(shared)
        }
        return (settings, owners)
    }

    /// The table with `link` stored at `index` and what it claims taken off the others.
    func placing(_ link: ChannelLink, at index: Int) -> ChannelLinkTable {
        var table = self
        for i in conflicts(link, at: index).links {
            var other = links[i]
            other.settings.subtract(link.settings.subtracting(.eq))
            other.eqBands &= ~link.eqBands
            other.tidy()
            table[i] = other
        }
        var link = link
        link.tidy()
        table[index] = link
        return table
    }

    /// A new link's settings: the usual ones no other link holds on these channels.
    func starting(_ channels: UInt16, input: Bool) -> ChannelLink {
        var link = ChannelLink()
        link.channels = channels
        link.settings = input ? .inputs : [.eq, .crossover, .gain, .mute]
        link.eqBands = ChannelLink.allBands
        link.keep = .gain
        let taken = conflicts(link, at: -1).settings
        guard taken != link.settings else { return link }
        link.settings.subtract(taken)
        if taken.contains(.eq) { link.eqBands = 0 }
        link.keep.formIntersection(link.settings)
        return link
    }

    /// Where a write of `value` to `channel` puts every member.  Mirrors the
    /// firmware's links_resolve(): a link that keeps differences stops when its
    /// first member reaches a limit.
    func resolve(_ channel: Int, _ setting: LinkSettings, _ value: Float, limits: ClosedRange<Float>,
                 current: (Int) -> Float) -> [Int: Float] {
        guard let link = link(for: setting, channel: channel) else { return [channel: value] }
        guard link.keep.contains(setting) else {
            return Dictionary(uniqueKeysWithValues: link.list.map { ($0, value) })
        }
        var step = value - current(channel)
        for c in link.list {
            step = min(step, max(limits.upperBound - current(c), 0))
            step = max(step, min(limits.lowerBound - current(c), 0))
        }
        let whole = step == value - current(channel)
        return Dictionary(uniqueKeysWithValues: link.list.map {
            ($0, $0 == channel && whole ? value : current($0) + step)
        })
    }
}

let BULK_LINKS_OFFSET: Int = 5168   // links[12], 24 bytes each

// MARK: - View model

extension DSPViewModel {
    static let linkTrimLimits: ClosedRange<Float> = -60...24
    static let linkGainLimits: ClosedRange<Float> = -60...12
    /// The longest output delay the device holds at 48 kHz (MAX_DELAY_SAMPLES).
    /// At 96 kHz the same delay line lasts half as long.
    var maxOutputDelay: Float { platformName == "RP2040" ? 21 : 42 }
    var linkDelayLimits: ClosedRange<Float> { 0...maxOutputDelay }

    func isLinkInput(_ channel: Int) -> Bool { channel < chOut1 }

    func linkChannelName(_ channel: Int) -> String {
        isLinkInput(channel) ? inputChannelName(channel)
            : (channelNames.indices.contains(channel) ? channelNames[channel] : "Output \(channel - chOut1 + 1)")
    }

    /// The link's own name, or its channels when the user gave none.
    func linkTitle(_ link: ChannelLink) -> String { link.name.isEmpty ? linkChannelList(link.channels) : link.name }

    func linkChannelList(_ channels: UInt16) -> String {
        csTargetList(channels).map(linkChannelName).joined(separator: ", ")
    }

    /// Channels a link may offer: the live inputs or the enabled outputs, whichever
    /// side `channel` is on, plus anything already in the link.
    func linkableChannels(with channel: Int, including link: UInt16 = 0) -> [Int] {
        let side = isLinkInput(channel) ? 0..<chOut1 : chOut1..<(chOut1 + numOutputChannels)
        return side.filter { c in
            c == channel || link & csTargetMask([c]) != 0
                || (isLinkInput(c) ? c < numMatrixInputs : outputEnabled[c - chOut1])
        }
    }

    /// The other half of a channel's stereo pair, when it can be linked.
    func stereoPartner(of channel: Int) -> Int? {
        let first = isLinkInput(channel) ? 0 : chOut1
        let partner = first + ((channel - first) ^ 1)
        return linkableChannels(with: channel).contains(partner) ? partner : nil
    }

    /// Live channels linked with `channel`, for the sidebar and the graph.
    func linkedChannels(with channel: Int) -> [Int] {
        let partners = channelLinks.partners(of: channel)
        guard partners != 0 else { return [] }
        return linkableChannels(with: channel).filter { partners & csTargetMask([$0]) != 0 }
    }

    // MARK: Values

    /// A member's trim or gain.
    func linkGain(_ channel: Int) -> Float {
        isLinkInput(channel) ? preampValue(channel) : outputGainDB[channel - chOut1]
    }

    /// The settings a link should hold identical but does not, as a loaded preset can
    /// leave it.  Never reported mid-drag, when only the device is up to date.
    func linkMismatch(_ link: ChannelLink) -> LinkSettings {
        guard link.isActive, linkDragEnd.map({ $0 < Date() }) ?? true, let first = link.list.first else { return [] }
        var out: LinkSettings = []
        for c in link.list.dropFirst() {
            if link.settings.contains(.eq), let a = channelData[first], let b = channelData[c],
               !a.isEmpty, !b.isEmpty,
               zip(a, b).enumerated().contains(where: { link.shares(.eq, band: $0.offset) && !linkBandsAgree($0.element.0, $0.element.1) }) {
                out.insert(.eq)
            }
            if link.settings.contains(.crossover), let a = xoverData[first], let b = xoverData[c],
               !a.isEmpty, !b.isEmpty, zip(a, b).contains(where: { !linkBandsAgree($0, $1) }) {
                out.insert(.crossover)
            }
            if link.identical.contains(.gain), abs(linkGain(first) - linkGain(c)) > 0.05 { out.insert(.gain) }
            guard first >= chOut1 else { continue }
            let a = first - chOut1, b = c - chOut1
            if link.settings.contains(.mute), outputMuted[a] != outputMuted[b] { out.insert(.mute) }
            if link.identical.contains(.delay), abs(outputDelayMS[a] - outputDelayMS[b]) > 0.005 { out.insert(.delay) }
        }
        return out
    }

    private func linkBandsAgree(_ a: FilterParams, _ b: FilterParams) -> Bool {
        SnapshotFilterParams(from: a) == SnapshotFilterParams(from: b)
    }

    // MARK: Changing links

    /// Stores `table` on the device, freeing settings before anything claims them.
    /// `match` then copies that channel's shared settings to the rest of its link.
    func setChannelLinks(_ table: ChannelLinkTable, match: (index: Int, from: Int)? = nil) {
        let old = channelLinks
        guard table != old || match != nil else { return }
        channelLinks = table
        if let match { copyLinkedSettings(table[match.index], from: match.from) }
        refreshLinkedVisibility()

        let writes = Self.linkWrites(from: old, to: table)
        let transport = transport, generation = transport.generation
        let bands = bandWriter
        Self.linkQueue.async { [weak self] in
            // Bands still on their way belong to the links as they were.
            let deadline = Date().addingTimeInterval(1)
            while !bands.isIdle, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
            var failed = false
            for (i, link) in writes {
                guard transport.generation == generation else { return }
                if transport.setAndWait(VC.LINK.ENTRY, value: UInt16(i), data: link.wire) != .ok { failed = true; break }
            }
            if !failed, let match {
                failed = transport.setAndWait(VC.LINK.MATCH, value: UInt16(match.index), data: Data([UInt8(match.from)])) != .ok
            }
            // Show what the device holds rather than what it refused.
            if failed, transport.generation == generation { self?.scheduleDeviceResync() }
        }
    }

    /// The records to send, in an order the device accepts: whatever gives settings
    /// up goes first.  Records that trade settings are cleared before either claims.
    static func linkWrites(from old: ChannelLinkTable, to new: ChannelLinkTable) -> [(index: Int, link: ChannelLink)] {
        let changed = (0..<ChannelLinkTable.count).filter { new[$0] != old[$0] }
        let giving = changed.filter { i in
            !new[i].isActive || (new[i].channels & ~old[i].channels == 0
                && new[i].settings.isSubset(of: old[i].settings) && new[i].eqBands & ~old[i].eqBands == 0)
        }
        let claiming = changed.filter { !giving.contains($0) }
        let clears = claiming.count > 1 ? claiming.filter { old[$0].isActive }.map { (index: $0, link: ChannelLink()) } : []
        return clears + (giving + claiming).map { (index: $0, link: new[$0]) }
    }

    private static let linkQueue = DispatchQueue(label: "com.foxdac.dspi.links", qos: .userInitiated)

    /// Blocks until every link write queued so far has been answered.  Off the main thread.
    static func waitForLinkWrites() { linkQueue.sync {} }

    /// What LINK.MATCH does on the device, shown at once.
    private func copyLinkedSettings(_ link: ChannelLink, from source: Int) {
        for c in link.list where c != source {
            if link.settings.contains(.eq), let from = channelData[source], var to = channelData[c] {
                for b in 0..<min(from.count, to.count) where link.shares(.eq, band: b) { to[b] = from[b] }
                channelData[c] = to
            }
            if link.settings.contains(.crossover), let from = xoverData[source] { xoverData[c] = from }
            if link.identical.contains(.gain) { applyLinkGain(c, linkGain(source)) }
            if !isLinkInput(c) {
                let a = source - chOut1, b = c - chOut1
                if link.settings.contains(.mute) { outputMuted[b] = outputMuted[a] }
                if link.identical.contains(.delay) { applyLinkDelay(b, outputDelayMS[a]) }
            }
            recomputeMagnitudes(for: c)
        }
    }

    func applyLinkGain(_ channel: Int, _ db: Float) {
        if isLinkInput(channel) { preampDB[channel] = db } else { outputGainDB[channel - chOut1] = db }
    }

    func applyLinkDelay(_ output: Int, _ ms: Float) {
        outputDelayMS[output] = ms
        channelDelays[output + chOut1] = ms
    }

    // MARK: Writing a linked value

    /// Called when a gain, trim or delay slider is grabbed.  Option moves this
    /// channel alone and so sets a new difference.
    func beginLinkableDrag() {
        linkDragIsSolo = NSEvent.modifierFlags.contains(.option)
        linkDragEnd = .distantFuture   // however long the slider is held still
    }

    func endLinkableDrag() {
        linkDragIsSolo = false
        linkDragEnd = nil
    }

    /// True when this write should leave the channel's link behind.  Where the link
    /// holds the setting identical there is no difference to set.
    func movesAlone(_ channel: Int, _ setting: LinkSettings) -> Bool {
        linkDragIsSolo && channelLinks.link(for: setting, channel: channel)?.keep.contains(setting) == true
    }

    /// Every channel a trim or gain write moves, with its new value.
    func linkedGains(_ channel: Int, _ db: Float) -> [Int: Float] {
        guard !movesAlone(channel, .gain) else { return [channel: db] }
        return channelLinks.resolve(channel, .gain, db,
                                    limits: isLinkInput(channel) ? Self.linkTrimLimits : Self.linkGainLimits,
                                    current: linkGain)
    }

    func linkedDelays(_ output: Int, _ ms: Float) -> [Int: Float] {
        guard !movesAlone(output + chOut1, .delay) else { return [output: ms] }
        let moved = channelLinks.resolve(output + chOut1, .delay, ms, limits: linkDelayLimits) {
            self.outputDelayMS[$0 - self.chOut1]
        }
        return Dictionary(uniqueKeysWithValues: moved.map { ($0.key - chOut1, $0.value) })
    }

    // MARK: Changes the device made

    /// Partner changes arrive per channel and per drag step.  They are gathered for a
    /// tenth of a second, and gains and delays until a local drag ends, because the
    /// drag works out partners from the values it started with.
    func holdLinkedChange(offset: UInt16, size: UInt16, payload: Data) -> Bool {
        let off = Int(offset)
        // The crossovers follow the EQ, and the names follow them.
        let band = off >= BULK_EQ_OFFSET && off < BULK_CHANNEL_NAMES_OFFSET
        guard band || Self.isLinkableValue(off) else { return false }
        heldLinkChanges[off] = (size, payload)
        scheduleHeldLinkChanges()
        return true
    }

    /// The device took our own write of these bytes after the partner changes held so
    /// far.  They are older, so showing them later would undo what the user just set.
    func dropHeldLinkChanges(offset: UInt16, size: UInt16) {
        guard !heldLinkChanges.isEmpty else { return }
        let start = Int(offset), end = start + Int(size)
        heldLinkChanges = heldLinkChanges.filter { $0.key < start || $0.key + Int($0.value.size) > end }
    }

    private func scheduleHeldLinkChanges() {
        guard !linkFlushScheduled else { return }
        linkFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.linkFlushScheduled = false
            let dragging = self.linkDragEnd.map { $0 > Date() } ?? false
            let ready = self.heldLinkChanges.filter { !dragging || !Self.isLinkableValue($0.key) }
            for (off, change) in ready {
                self.heldLinkChanges[off] = nil
                self.applyNotifiedParamChange(offset: UInt16(off), size: change.size, payload: change.payload)
            }
            if !self.heldLinkChanges.isEmpty { self.scheduleHeldLinkChanges() }
        }
    }

    /// Trims, output gains, mutes and delays.
    static func isLinkableValue(_ off: Int) -> Bool {
        (off >= BULK_PREAMP_OFFSET && off < BULK_PREAMP_OFFSET + MAX_MATRIX_INPUTS * 4)
            || (off >= BULK_OUTPUTS_OFFSET && off < BULK_OUTPUTS_OFFSET + WIRE_MAX_OUTPUT_CHANNELS * 12)
            || (off >= BULK_DELAYS_OFFSET && off < BULK_DELAYS_OFFSET + WIRE_MAX_CHANNELS * 4)
    }

    /// Marks a local drag; it ends at the commit, or by itself if none comes.
    func noteLinkDrag() { linkDragEnd = max(linkDragEnd ?? .distantPast, Date().addingTimeInterval(5)) }

    /// One link, trim, gain, mute or delay the device reported.  False when `off` is none of these.
    func applyNotifiedLinkable(offset off: Int, size: Int, payload: Data) -> Bool {
        if size == ChannelLink.size, off >= BULK_LINKS_OFFSET,
           off < BULK_LINKS_OFFSET + ChannelLinkTable.count * ChannelLink.size,
           let link = ChannelLink(payload) {
            let i = (off - BULK_LINKS_OFFSET) / ChannelLink.size
            if channelLinks[i] != link {
                channelLinks[i] = link
                refreshLinkedVisibility()
            }
            return true
        }
        guard Self.isLinkableValue(off) else { return false }
        let float: Float? = size == 4 && payload.count >= 4
            ? payload.withUnsafeBytes { $0.loadUnaligned(as: Float.self) } : nil
        if off >= BULK_PREAMP_OFFSET, off < BULK_PREAMP_OFFSET + MAX_MATRIX_INPUTS * 4 {
            guard let float else { return false }
            let ch = (off - BULK_PREAMP_OFFSET) / 4
            if preampDB[ch] != float { preampDB[ch] = float }
            return true
        }
        if off >= BULK_DELAYS_OFFSET, off < BULK_DELAYS_OFFSET + WIRE_MAX_CHANNELS * 4 {
            guard let float else { return false }
            let ch = (off - BULK_DELAYS_OFFSET) / 4
            if channelDelays[ch] != float { channelDelays[ch] = float }
            return true
        }
        let output = (off - BULK_OUTPUTS_OFFSET) / 12, field = (off - BULK_OUTPUTS_OFFSET) % 12
        guard output < outputGainDB.count else { return true }
        switch field {
        case 1 where size == 1 && !payload.isEmpty:
            let muted = payload[payload.startIndex] != 0
            if outputMuted[output] != muted { outputMuted[output] = muted }
        case 4:
            guard let float else { return false }
            if outputGainDB[output] != float { outputGainDB[output] = float }
        case 8:
            guard let float else { return false }
            if outputDelayMS[output] != float { outputDelayMS[output] = float }
        default:
            return false
        }
        return true
    }

    // MARK: One band

    /// Whether this channel's link shares `band`, or nil when its link has no EQ to offer.
    func bandLinkState(_ channel: Int, band: Int) -> Bool? {
        if channelLinks.link(for: .eq, band: band, channel: channel) != nil { return true }
        return channelLinks.holding(channel).contains { channelLinks[$0].settings.contains(.eq) } ? false : nil
    }

    func setBandLinked(_ channel: Int, band: Int, _ linked: Bool) {
        let holding = channelLinks.holding(channel)
        guard let i = holding.first(where: {
            linked ? channelLinks[$0].settings.contains(.eq) : channelLinks[$0].shares(.eq, band: band)
        }) else { return }
        var link = channelLinks[i]
        link.setBand(band, linked)
        guard linked else { return setChannelLinks(channelLinks.placing(link, at: i)) }

        let table = channelLinks.placing(link, at: i)
        let input = isLinkInput(channel)
        let differs = link.list.contains { c in
            guard let a = channelData[channel], let b = channelData[c],
                  a.indices.contains(band), b.indices.contains(band) else { return false }
            return !linkBandsAgree(a[band], b[band])
        }
        let owners = channelLinks.conflicts(link, at: i).links.map { linkTitle(channelLinks[$0]) }
        if differs || !owners.isEmpty {
            let alert = NSAlert()
            alert.messageText = differs ? "Copy band \(band + 1) to the linked channels?" : "Move band \(band + 1) to this link?"
            var text: [String] = []
            if !owners.isEmpty {
                text.append("This band is already shared in \(ListFormatter.localizedString(byJoining: owners)) and will leave it.")
            }
            if differs {
                // The device copies everything the link holds identical, not only this band.
                let others = linkMismatch(channelLinks[i])
                text.append("\(linkChannelList(link.channels)) have different settings. Linking copies the "
                    + (others.isEmpty ? "band" : "shared \(others.union(.eq).list(input: input))")
                    + " from \(linkChannelName(channel)) to the others.")
            }
            alert.informativeText = text.joined(separator: " ")
            alert.addButton(withTitle: differs ? "Copy and Link" : "Move Band")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        setChannelLinks(table, match: differs ? (i, channel) : nil)
    }

    // MARK: Upgrade

    private static func storedPairLinksKey(_ serial: String) -> String { "linkedInputPairs.\(serial)" }

    /// Input pairs used to be linked by this app and remembered per device.  Moves
    /// that choice into the current preset once, then forgets it.
    func adoptStoredPairLinks() {
        guard let serial = selectedDevice?.serial, !serial.isEmpty else { return }
        let key = Self.storedPairLinksKey(serial)
        guard let mask = UserDefaults.standard.object(forKey: key) as? Int else { return }
        UserDefaults.standard.removeObject(forKey: key)
        setChannelLinks(Self.adopting(pairs: UInt8(truncatingIfNeeded: mask), into: channelLinks,
                                      inputCount: chOut1) { self.linkMismatch($0).isEmpty })
    }

    /// `matches` keeps a pair that has drifted apart unlinked, so nothing the user hears changes.
    static func adopting(pairs: UInt8, into table: ChannelLinkTable, inputCount: Int,
                         matches: (ChannelLink) -> Bool) -> ChannelLinkTable {
        var table = table
        for pair in 0..<(inputCount / 2) {
            let channels = csTargetMask([2 * pair, 2 * pair + 1])
            let existing = table.active.first { table[$0].channels == channels && table[$0].name.isEmpty }
            if pairs & (1 << UInt8(pair)) == 0 {
                if let existing { table[existing] = ChannelLink() }
            } else if table.partners(of: 2 * pair) == 0, table.partners(of: 2 * pair + 1) == 0,
                      let free = table.freeIndex {
                let link = table.starting(channels, input: true)
                if matches(link) { table[free] = link }
            }
        }
        return table
    }
}
