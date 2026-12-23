import Foundation

// Which channels a control surface record may name, and how they read on screen.
// Masks are in the noun's own target space, exactly as they go on the wire.

struct CsChannelLayout: Equatable {
    var inputCount: Int
    var outputCount: Int
    /// The preset's channel links and each output's limiter group (0 for none):
    /// channels that share the setting a function changes are one choice.
    var links = ChannelLinkTable()
    var limiterGroups: [Int] = []

    static let peqBands = Array(0..<10)
    static let crossoverBands = Array(20..<(20 + WIRE_MAX_XOVER_BANDS))

    // MARK: Target space

    /// Targets this device has for `nd`, never more than the mask can hold.
    func targetCount(_ nd: CsNounDesc) -> Int {
        guard nd.isTargeted else { return 0 }
        let count = min(Int(nd.targetCount), 16)
        switch nd.targetKind {
        case CS_TARGET_INPUT_CH:  return min(count, inputCount)
        case CS_TARGET_OUTPUT_CH: return min(count, outputCount)
        case CS_TARGET_AUX:       return count
        default:                  return min(count, inputCount + outputCount)
        }
    }

    /// The DSP channel (inputs first, then outputs) behind a target, or nil for
    /// an auxiliary output, which is not a channel.
    func dspChannel(_ target: Int, _ nd: CsNounDesc) -> Int? {
        switch nd.targetKind {
        case CS_TARGET_NONE, CS_TARGET_AUX: return nil
        case CS_TARGET_OUTPUT_CH:           return target + inputCount
        default:                            return target
        }
    }

    // MARK: Validity

    /// PEQ bands fit every channel; crossover bands only outputs, and only for
    /// filter frequency and bypass.
    func bandValid(noun: Int, band: Int, dspChannel ch: Int) -> Bool {
        if Self.peqBands.contains(band) { return true }
        return Self.crossoverBands.contains(band) && ch >= inputCount
            && (noun == CS_NOUN_FILTER_FREQ || noun == CS_NOUN_FILTER_BYPASS)
    }

    /// Targets the picker offers.  `band` matters only to a filter noun.
    func choices(_ nd: CsNounDesc, noun: Int, band: Int) -> [Int] {
        (0..<targetCount(nd)).filter { !nd.hasBand || bandValid(noun: noun, band: band, dspChannel: $0) }
    }

    /// Bands valid on every selected channel, so choosing one never drops any.
    /// With nothing selected, every band some channel could take.
    func bands(_ nd: CsNounDesc, noun: Int, targets: UInt16) -> [Int] {
        guard nd.hasBand else { return [] }
        let selected = csTargetList(targets)
        let all = Self.peqBands + Self.crossoverBands
        guard !selected.isEmpty else {
            return all.filter { band in (0..<targetCount(nd)).contains { bandValid(noun: noun, band: band, dspChannel: $0) } }
        }
        return all.filter { band in selected.allSatisfy { bandValid(noun: noun, band: band, dspChannel: $0) } }
    }

    /// Why a record with these targets would be refused, or nil.
    func problem(_ targets: UInt16, _ nd: CsNounDesc, noun: Int, band: Int) -> String? {
        guard nd.isTargeted else { return nil }
        let aux = nd.targetKind == CS_TARGET_AUX
        if targets == 0 { return aux ? "Choose an auxiliary output" : "Choose at least one channel" }
        if aux, targets.nonzeroBitCount > 1 { return "Choose a single auxiliary output" }
        let allowed = csTargetMask(choices(nd, noun: noun, band: band))
        return targets & ~allowed == 0 ? nil : "A selected channel does not fit this function"
    }

    // MARK: Linked channels

    /// Channels one choice stands for, as targets of the function's own kind.
    struct Linked: Equatable {
        var targets: UInt16
        /// The link's name, empty when the user gave none.
        var name: String
    }

    /// The channel-link setting a function changes, or nil.
    static func linkSetting(noun: Int, band: Int) -> LinkSettings? {
        switch noun {
        case CS_NOUN_PREAMP, CS_NOUN_OUTPUT_GAIN: return .gain
        case CS_NOUN_OUTPUT_MUTE:                 return .mute
        case CS_NOUN_OUTPUT_DELAY:                return .delay
        case CS_NOUN_FILTER_FREQ, CS_NOUN_FILTER_GAIN, CS_NOUN_FILTER_Q, CS_NOUN_FILTER_TYPE, CS_NOUN_FILTER_BYPASS:
            return crossoverBands.contains(band) ? .crossover : .eq
        default: return nil
        }
    }

    /// The targets that share what this function changes, two or more to a group.
    func linked(_ nd: CsNounDesc, noun: Int, band: Int) -> [Linked] {
        let offered = csTargetMask(choices(nd, noun: noun, band: band))
        var groups: [Linked] = []
        if let setting = Self.linkSetting(noun: noun, band: band) {
            // Targets that number outputs from zero sit below the DSP channels by the input count.
            let shift = nd.targetKind == CS_TARGET_OUTPUT_CH ? inputCount : 0
            for i in links.active where links[i].shares(setting, band: band) {
                groups.append(Linked(targets: csTargetMask(links[i].list.map { $0 - shift }) & offered, name: links[i].name))
            }
        } else if noun == CS_NOUN_LIMITER || noun == CS_NOUN_LIMITER_THRESHOLD || noun == CS_NOUN_LIMITER_RELEASE {
            for group in 1...4 {
                let outputs = limiterGroups.indices.filter { limiterGroups[$0] == group }
                groups.append(Linked(targets: csTargetMask(outputs) & offered, name: "Limiter \(limiterLinkGroupName(group))"))
            }
        }
        return groups.filter { $0.targets.nonzeroBitCount > 1 }
    }

    /// `targets` with the rest of every group it touches: the channels that move.
    func moved(_ targets: UInt16, _ nd: CsNounDesc, noun: Int, band: Int) -> UInt16 {
        linked(nd, noun: noun, band: band).reduce(targets) { $1.targets & targets != 0 ? $0 | $1.targets : $0 }
    }

    /// True when everything selected is one link.
    func isOneLink(_ targets: UInt16, _ nd: CsNounDesc, noun: Int, band: Int) -> Bool {
        targets != 0 && linked(nd, noun: noun, band: band).contains { targets & ~$0.targets == 0 }
    }

    // MARK: Changing the function

    /// The selection after a control's function changes: what still fits, a
    /// band that fits it, and the old targets that were dropped.
    func retarget(_ targets: UInt16, band: Int, from old: CsNounDesc?, to nd: CsNounDesc,
                  noun: Int) -> (targets: UInt16, band: Int, dropped: [Int]) {
        let oldAux = old?.targetKind == CS_TARGET_AUX, newAux = nd.targetKind == CS_TARGET_AUX
        var kept: UInt16 = 0
        var dropped: [Int] = []
        if let old, old.isTargeted {
            for t in csTargetList(targets) {
                var moved: Int?
                if oldAux || newAux {
                    moved = oldAux && newAux ? t : nil
                } else if let ch = dspChannel(t, old) {
                    moved = nd.targetKind == CS_TARGET_OUTPUT_CH ? ch - inputCount : ch
                }
                if let moved, moved >= 0, moved < targetCount(nd) { kept |= 1 << UInt16(moved) }
                else { dropped.append(t) }
            }
        }
        guard nd.isTargeted else { return (0, 0, []) }
        // A control new to channels starts on the first one, like every other field's default.
        if kept == 0, dropped.isEmpty, old?.isTargeted != true, targetCount(nd) > 0 {
            kept = moved(1, nd, noun: noun, band: 0)
        }
        guard nd.hasBand else { return (kept, 0, dropped) }
        let bands = bands(nd, noun: noun, targets: kept)
        return (kept, bands.contains(band) ? band : (bands.first ?? 0), dropped)
    }

    // MARK: Text

    /// Short text for a closed picker and for summaries: names while they fit,
    /// "All Outputs" for a whole set, else a count (`collapsedNames` has the list).
    /// Linked channels read as their link.
    func summary(_ selected: UInt16, _ nd: CsNounDesc, noun: Int = 0, band: Int = 0,
                 name: (Int) -> String) -> String {
        let targets = moved(selected, nd, noun: noun, band: band)
        let list = csTargetList(targets)
        if nd.targetKind == CS_TARGET_AUX {
            return list.isEmpty ? "No Auxiliary Output" : list.map(name).joined(separator: ", ")
        }
        guard !list.isEmpty else { return "No Channels" }
        if list.count > 1 {
            let all = targets == csTargetMask(Array(0..<targetCount(nd)))
            switch nd.targetKind {
            case CS_TARGET_INPUT_CH:  if all { return "All Inputs" }
            case CS_TARGET_OUTPUT_CH: if all { return "All Outputs" }
            default:
                if all { return "All Channels" }
                // Filtered, not a range: until the platform is known the input
                // count can exceed the channels the device reports.
                let channels = 0..<targetCount(nd)
                if targets == csTargetMask(channels.filter { $0 < inputCount }) { return "All Inputs" }
                if targets == csTargetMask(channels.filter { $0 >= inputCount }) { return "All Outputs" }
            }
        }
        let groups = linked(nd, noun: noun, band: band).filter { !$0.name.isEmpty && $0.targets & targets != 0 }
        let items = list.compactMap { t -> String? in
            guard let group = groups.first(where: { $0.targets & csTargetMask([t]) != 0 }) else { return name(t) }
            return csTargetList(group.targets).first == t ? group.name : nil
        }
        let names = items.joined(separator: ", ")
        return items.count == 1 || (items.count <= 3 && names.count <= Self.summaryLimit)
            ? names : "\(list.count) Channels"
    }

    /// Longest list of names a closed picker shows whole; beyond it, a count.
    static let summaryLimit = 28

    /// The channel names when `summary` shows a count or a link's name instead, else nil.
    func collapsedNames(_ selected: UInt16, _ nd: CsNounDesc, noun: Int = 0, band: Int = 0,
                        name: (Int) -> String) -> String? {
        let list = csTargetList(moved(selected, nd, noun: noun, band: band))
        let names = list.map(name).joined(separator: ", ")
        let summary = summary(selected, nd, noun: noun, band: band, name: name)
        guard nd.targetKind != CS_TARGET_AUX, !list.isEmpty, summary != names, !summary.hasPrefix("All ") else { return nil }
        return names
    }

    /// True when a selected input is what keeps the crossover bands off the band list.
    func inputsHideCrossover(_ targets: UInt16, _ nd: CsNounDesc, noun: Int) -> Bool {
        nd.hasBand && bandValid(noun: noun, band: Self.crossoverBands[0], dspChannel: inputCount)
            && csTargetList(targets).contains { $0 < inputCount }
    }
}

/// Set bits, ascending.
func csTargetList(_ targets: UInt16) -> [Int] { (0..<16).filter { targets & (1 << UInt16($0)) != 0 } }

func csTargetMask(_ targets: [Int]) -> UInt16 {
    targets.reduce(0) { $1 >= 0 && $1 < 16 ? $0 | (1 << UInt16($1)) : $0 }
}

// MARK: - Automatic page labels

/// The title a display draws when a page has no custom label.  Mirrors the
/// firmware's `disp_format_label()`.
enum CsPageLabel {
    /// The firmware's short noun names, indexed by CsNoun.
    static let nounLabels: [String] = [
        "Volume", "Max Volume", "Mute", "Loudness", "Crossfeed", "Leveller", "Preset", "Input", "Clip", "EQ Bypass",
        "LG Sync", "XF Preset", "XF ITD", "Lev Amount", "Lev Speed", "Lev Look", "Preamp", "Gain", "Mute", "Enable",
        "Freq", "Flt Gain", "Q", "Flt Type", "Flt Byp", "Generator", "DAC Mute", "Clip", "Level", "SPDIF Lock",
        "Rate", "USB Stream", "ADAT Out", "LG Source", "LG Muted", "Upmix", "Centre Md", "Surr Mode", "Upmix Str", "Centre Wid",
        "Presence", "PsyBass", "PB Cutoff", "PB Harm", "PB Drive", "PB Char", "PB Orig", "Delay", "Reload", "Ref SPL",
        "Loud Amt", "In Level", "Macro", "CPU", "Page", "Edit", "Value", "Subharm", "Sub 24-36", "Sub 36-56",
        "LF Boost", "Sub 56-80", "Sub Select", "Sub Depth", "Sub Hold", "Sub Ceil", "Sub Link", "Sub Solo", "Aux", "Aux",
        "Tube", "Tube Drive", "Tube Type", "Tube Mix", "Limiter", "Lim Thr", "Lim Rel", "Lim Link", "Lim GR", "Save",
        "Latency", "BT Play", "BT Pause", "BT Stop", "BT Next", "BT Prev", "BT Toggle", "BT Title", "BT Artist", "BT Album",
        "BT Playing", "BT Progress", "Now Playing", "BT Track", "Wi-Fi", "IP Address", "Wi-Fi Signal", "Wi-Fi Link", "Wi-Fi Enable", "Bluetooth",
        "AirPlay", "Bluetooth", "BT Bitrate", "BT Signal", "BT Buffer", "AirPlay", "AirPlay Bitrate", "SPDIF Format", "BT Link", "Previous",
        "Automations", "Tone", "Bass", "Treble", "Tilt", "Tone Mode",
    ]

    static func nounLabel(_ noun: Int) -> String { nounLabels.indices.contains(noun) ? nounLabels[noun] : "?" }

    /// False for the text pages whose own content fills the title row.
    static func drawsTitle(_ noun: Int) -> Bool {
        noun != CS_NOUN_BT_NOW_PLAYING && noun != CS_NOUN_BT_TRACK && noun != CS_NOUN_WIFI_STATUS
    }

    /// `columns` is the panel's row width; a list too long for it becomes a count.
    static func automatic(_ page: CsDisplayPage, nd: CsNounDesc, layout: CsChannelLayout,
                          columns: Int, auxName: (Int) -> String) -> String {
        let base = nounLabel(Int(page.noun))
        let list = csTargetList(page.targets)
        guard nd.isTargeted, let first = list.first else { return base }
        if nd.targetKind == CS_TARGET_AUX {
            let name = auxName(first)
            let suffix = Int(page.noun) == CS_NOUN_AUX_LEVEL ? " Level" : ""
            return (name.isEmpty ? "\(base) \(first + 1)" : name) + suffix
        }
        let index = Int(page.index), xover = CsChannelLayout.crossoverBands[0]
        let band = !nd.hasBand ? "" : (index >= xover ? "X\(index - xover + 1) " : "B\(index + 1) ")
        // DSP channels are named as the inputs or outputs they are; a mixed set is counted.
        let dsp = nd.targetKind != CS_TARGET_INPUT_CH && nd.targetKind != CS_TARGET_OUTPUT_CH
        let isOut = dsp ? first >= layout.inputCount : nd.targetKind == CS_TARGET_OUTPUT_CH
        let offset = dsp && isOut ? layout.inputCount : 0
        let total = layout.targetCount(nd)
        let prefix = isOut ? "Out" : "In"
        let sideCount = !dsp ? total : (isOut ? total - layout.inputCount : min(layout.inputCount, total))
        let mixed = dsp && !isOut && list.contains { $0 >= layout.inputCount }
        var channels = prefix + list.map { "\($0 - offset + 1)" }.joined(separator: ",")
        if dsp, list.count > 1, list.count == total {
            channels = "All Ch"
        } else if mixed {
            channels = "\(list.count) ch"
        } else if list.count > 1, list.count == sideCount {
            channels = "All \(prefix)"
        } else if list.count > 2, let last = list.last, last - first == list.count - 1 {
            channels = "\(prefix)\(first - offset + 1)-\(last - offset + 1)"
        }
        let label = "\(channels) \(band)\(base)"
        guard list.count > 1, label.count > columns else { return label }
        return "\(list.count) ch \(band)\(base)"
    }
}

/// Text columns of a display model's title row (the small font on the graphic panels).
func csDisplayColumns(_ model: Int) -> Int {
    switch model {
    case CS_DISP_MODEL_LCD1602, CS_DISP_MODEL_CHAR_OLED_16X2: return 16
    case CS_DISP_MODEL_LCD2004, CS_DISP_MODEL_CHAR_OLED_20X2, CS_DISP_MODEL_CHAR_OLED_20X4: return 20
    default: return 21
    }
}
