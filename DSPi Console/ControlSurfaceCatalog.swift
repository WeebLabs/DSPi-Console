import Foundation

// The control surface noun catalogue: names and picker grouping, plus the rules
// that decide which picker offers a noun.  Ranges, kinds and action masks always
// come from the device (`CsNounDesc`); only presentation lives here.

/// One submenu of the control surface noun pickers.
struct CsNounCategory {
    let name: String
    let nouns: [Int]
    /// Name prefixes dropped from an item shown inside this submenu: the
    /// submenu title already says it ("Crossfeed > Preset", not
    /// "Crossfeed > Crossfeed Preset").
    var strip: [String] = []
    /// The family's on/off noun.  Its full name is just the family name, so
    /// inside the submenu it reads "Enable/Disable" instead.
    var enableNoun: Int? = nil
}

enum CsCatalog {
    /// Display grouping for the Controls and display page pickers.  Ordered
    /// categories, each listing the nouns it contains; a menu filters these to
    /// the ones it can actually use.  A noun not named here (a future
    /// firmware's addition) still appears, under "Other".
    static let categories: [CsNounCategory] = [
        CsNounCategory(name: "Volume & Mute",
                       nouns: [CS_NOUN_USER_VOLUME, CS_NOUN_MASTER_VOLUME, CS_NOUN_USER_MUTE]),
        CsNounCategory(name: "Loudness",
                       nouns: [CS_NOUN_LOUDNESS, CS_NOUN_LOUDNESS_SPL, CS_NOUN_LOUDNESS_INTENSITY],
                       strip: ["Loudness"], enableNoun: CS_NOUN_LOUDNESS),
        CsNounCategory(name: "Tone",
                       nouns: [CS_NOUN_TONE, CS_NOUN_TONE_MODE, CS_NOUN_TONE_BASS, CS_NOUN_TONE_TREBLE,
                               CS_NOUN_TONE_TILT],
                       strip: ["Tone"], enableNoun: CS_NOUN_TONE),
        CsNounCategory(name: "Crossfeed",
                       nouns: [CS_NOUN_CROSSFEED, CS_NOUN_CROSSFEED_PRESET, CS_NOUN_CROSSFEED_ITD],
                       strip: ["Crossfeed"], enableNoun: CS_NOUN_CROSSFEED),
        CsNounCategory(name: "Volume Leveller",
                       nouns: [CS_NOUN_LEVELLER, CS_NOUN_LEVELLER_AMOUNT,
                               CS_NOUN_LEVELLER_SPEED, CS_NOUN_LEVELLER_LOOKAHEAD],
                       strip: ["Leveller"], enableNoun: CS_NOUN_LEVELLER),
        CsNounCategory(name: "Psychoacoustic Bass",
                       nouns: [CS_NOUN_PSYBASS, CS_NOUN_PSYBASS_CUTOFF, CS_NOUN_PSYBASS_HARMONICS,
                               CS_NOUN_PSYBASS_DRIVE, CS_NOUN_PSYBASS_CHARACTER,
                               CS_NOUN_PSYBASS_ORIGINAL],
                       strip: ["Psych Bass"], enableNoun: CS_NOUN_PSYBASS),
        CsNounCategory(name: "Subharmonic Synth",
                       nouns: [CS_NOUN_SUBHARM, CS_NOUN_SUBHARM_LOW, CS_NOUN_SUBHARM_HIGH,
                               CS_NOUN_SUBHARM_TOP, CS_NOUN_SUBHARM_BOOST,
                               CS_NOUN_SUBHARM_SELECT, CS_NOUN_SUBHARM_DEPTH,
                               CS_NOUN_SUBHARM_HOLD, CS_NOUN_SUBHARM_CEILING,
                               CS_NOUN_SUBHARM_LINK, CS_NOUN_SUBHARM_SOLO],
                       strip: ["Subharm"], enableNoun: CS_NOUN_SUBHARM),
        CsNounCategory(name: "Tube Modeller",
                       nouns: [CS_NOUN_TUBE, CS_NOUN_TUBE_TYPE, CS_NOUN_TUBE_DRIVE, CS_NOUN_TUBE_MIX],
                       strip: ["Tube"], enableNoun: CS_NOUN_TUBE),
        CsNounCategory(name: "Upmixer",
                       nouns: [CS_NOUN_UPMIX, CS_NOUN_UPMIX_CENTER_MODE, CS_NOUN_UPMIX_SURROUND_MODE,
                               CS_NOUN_UPMIX_STRENGTH, CS_NOUN_UPMIX_WIDTH, CS_NOUN_UPMIX_PRESENCE],
                       strip: ["Upmixer"], enableNoun: CS_NOUN_UPMIX),
        CsNounCategory(name: "Output Limiter",
                       nouns: [CS_NOUN_LIMITER, CS_NOUN_LIMITER_THRESHOLD, CS_NOUN_LIMITER_RELEASE,
                               CS_NOUN_LIMITER_LINK, CS_NOUN_LIMITER_GR],
                       strip: ["Limiter"], enableNoun: CS_NOUN_LIMITER),
        CsNounCategory(name: "Device",
                       nouns: [CS_NOUN_PRESET, CS_NOUN_PRESET_PREVIOUS, CS_NOUN_PRESET_RELOAD, CS_NOUN_PRESET_SAVE,
                               CS_NOUN_INPUT_SOURCE, CS_NOUN_LG_SYNC, CS_NOUN_OUTPUT_LATENCY]),
        CsNounCategory(name: "Bluetooth",
                       nouns: [CS_NOUN_BT_ENABLE, CS_NOUN_BT_PLAY_PAUSE, CS_NOUN_BT_PLAY, CS_NOUN_BT_PAUSE,
                               CS_NOUN_BT_STOP, CS_NOUN_BT_NEXT, CS_NOUN_BT_PREV, CS_NOUN_BT_CONNECTED, CS_NOUN_BT_PLAYING,
                               CS_NOUN_BT_PROGRESS, CS_NOUN_BT_NOW_PLAYING, CS_NOUN_BT_TRACK,
                               CS_NOUN_BT_TITLE, CS_NOUN_BT_ARTIST, CS_NOUN_BT_ALBUM,
                               CS_NOUN_BT_STREAM, CS_NOUN_BT_BITRATE, CS_NOUN_BT_SIGNAL,
                               CS_NOUN_BT_BUFFER],
                       strip: ["Bluetooth"], enableNoun: CS_NOUN_BT_ENABLE),
        CsNounCategory(name: "AirPlay",
                       nouns: [CS_NOUN_AIRPLAY_ENABLE, CS_NOUN_AIRPLAY_STREAM, CS_NOUN_AIRPLAY_BITRATE],
                       strip: ["AirPlay"], enableNoun: CS_NOUN_AIRPLAY_ENABLE),
        CsNounCategory(name: "Wi-Fi",
                       nouns: [CS_NOUN_WIFI_ENABLE, CS_NOUN_WIFI_STATUS, CS_NOUN_WIFI_IP,
                               CS_NOUN_WIFI_RSSI, CS_NOUN_WIFI_CONNECTED],
                       strip: ["Wi-Fi"], enableNoun: CS_NOUN_WIFI_ENABLE),
        CsNounCategory(name: "Channels",
                       nouns: [CS_NOUN_PREAMP, CS_NOUN_OUTPUT_GAIN, CS_NOUN_OUTPUT_MUTE,
                               CS_NOUN_OUTPUT_ENABLE, CS_NOUN_OUTPUT_DELAY]),
        CsNounCategory(name: "Filters",
                       nouns: [CS_NOUN_EQ_BYPASS, CS_NOUN_FILTER_FREQ, CS_NOUN_FILTER_GAIN,
                               CS_NOUN_FILTER_Q, CS_NOUN_FILTER_TYPE, CS_NOUN_FILTER_BYPASS],
                       strip: ["Filter"]),
        CsNounCategory(name: "Tools", nouns: [CS_NOUN_MACRO, CS_NOUN_AUTOMATION_ARM, CS_NOUN_SIGGEN,
                                              CS_NOUN_DAC_MUTE_TEST, CS_NOUN_CLIP]),
        CsNounCategory(name: "Display",
                       nouns: [CS_NOUN_DISPLAY_PAGE, CS_NOUN_PAGE_VALUE, CS_NOUN_DISPLAY_EDIT],
                       strip: ["Display"]),
        CsNounCategory(name: "Auxiliary Outputs",
                       nouns: [CS_NOUN_AUX, CS_NOUN_AUX_LEVEL],
                       strip: ["Aux"], enableNoun: CS_NOUN_AUX),
        CsNounCategory(name: "Status",
                       nouns: [CS_NOUN_CPU_LOAD, CS_NOUN_CLIP_CH, CS_NOUN_LEVEL, CS_NOUN_INPUT_LEVEL_MAX,
                               CS_NOUN_SPDIF_LOCK, CS_NOUN_SPDIF_FORMAT, CS_NOUN_SAMPLE_RATE,
                               CS_NOUN_USB_STREAMING, CS_NOUN_ADAT_ACTIVE, CS_NOUN_LG_PRESENT,
                               CS_NOUN_LG_MUTED]),
    ]

    /// `valid` bucketed into `categories` in their order, empty categories
    /// dropped and nouns no category names collected under "Other".
    static func groups(of valid: [Int]) -> [(cat: CsNounCategory, nouns: [Int])] {
        let validSet = Set(valid)
        var used = Set<Int>()
        var groups: [(cat: CsNounCategory, nouns: [Int])] = []
        for cat in categories {
            let ns = cat.nouns.filter { validSet.contains($0) }
            guard !ns.isEmpty else { continue }
            ns.forEach { used.insert($0) }
            groups.append((cat, ns))
        }
        let others = valid.filter { !used.contains($0) }
        if !others.isEmpty { groups.append((CsNounCategory(name: "Other", nouns: others), others)) }
        return groups
    }

    /// Full display name.  `indicator` is true for an LED, which shows a
    /// state where a control performs an action.
    static func nounName(_ noun: Int, indicator: Bool) -> String {
        // A few nouns read differently as an indicator vs. a control: an LED
        // "Clipping" shows the state, while a button's job is the clearing.
        if !indicator {
            if noun == CS_NOUN_CLIP { return "Clear Clipping" }
            if noun == CS_NOUN_DAC_MUTE_TEST { return "Test DAC Mute" }
            if noun == CS_NOUN_PRESET_RELOAD { return "Reload Preset" }
        }
        // Trigger only, so it never shows as an indicator.
        if noun == CS_NOUN_PRESET_SAVE { return "Save Preset" }
        switch noun {
        case CS_NOUN_USER_VOLUME:        return "Volume"
        case CS_NOUN_MASTER_VOLUME:      return "Master Volume"
        case CS_NOUN_USER_MUTE:          return "Mute"
        case CS_NOUN_LOUDNESS:           return "Loudness"
        case CS_NOUN_CROSSFEED:          return "Crossfeed"
        case CS_NOUN_LEVELLER:           return "Volume Leveller"
        case CS_NOUN_PRESET:             return "Preset"
        case CS_NOUN_INPUT_SOURCE:       return "Input Source"
        case CS_NOUN_CLIP:               return "Clipping"
        case CS_NOUN_EQ_BYPASS:          return "EQ Bypass"
        case CS_NOUN_LG_SYNC:            return "LG Sound Sync"
        case CS_NOUN_CROSSFEED_PRESET:   return "Crossfeed Preset"
        case CS_NOUN_CROSSFEED_ITD:      return "Crossfeed ITD"
        case CS_NOUN_LEVELLER_AMOUNT:    return "Leveller Amount"
        case CS_NOUN_LEVELLER_SPEED:     return "Leveller Speed"
        case CS_NOUN_LEVELLER_LOOKAHEAD: return "Leveller Lookahead"
        case CS_NOUN_PREAMP:             return "Input Preamp"
        case CS_NOUN_OUTPUT_GAIN:        return "Output Gain"
        case CS_NOUN_OUTPUT_MUTE:        return "Output Mute"
        case CS_NOUN_OUTPUT_ENABLE:      return "Output Enable"
        case CS_NOUN_FILTER_FREQ:        return "Filter Frequency"
        case CS_NOUN_FILTER_GAIN:        return "Filter Gain"
        case CS_NOUN_FILTER_Q:           return "Filter Q"
        case CS_NOUN_FILTER_TYPE:        return "Filter Type"
        case CS_NOUN_FILTER_BYPASS:      return "Filter Bypass"
        case CS_NOUN_SIGGEN:             return "Signal Generator"
        case CS_NOUN_DAC_MUTE_TEST:      return "DAC Mute Test"
        case CS_NOUN_CLIP_CH:            return "Channel Clipping"
        case CS_NOUN_LEVEL:              return "Channel Level"
        case CS_NOUN_SPDIF_LOCK:         return "S/PDIF Lock"
        case CS_NOUN_SAMPLE_RATE:        return "Sample Rate"
        case CS_NOUN_USB_STREAMING:      return "USB Streaming"
        case CS_NOUN_ADAT_ACTIVE:        return "ADAT Active"
        case CS_NOUN_LG_PRESENT:         return "LG Source Present"
        case CS_NOUN_LG_MUTED:           return "LG Muted"
        case CS_NOUN_UPMIX:              return "Upmixer"
        case CS_NOUN_UPMIX_CENTER_MODE:  return "Upmixer Centre Mode"
        case CS_NOUN_UPMIX_SURROUND_MODE: return "Upmixer Surround Mode"
        case CS_NOUN_UPMIX_STRENGTH:     return "Upmixer Strength"
        case CS_NOUN_UPMIX_WIDTH:        return "Upmixer Width"
        case CS_NOUN_UPMIX_PRESENCE:     return "Upmixer Presence"
        case CS_NOUN_PSYBASS:            return "Psychoacoustic Bass"
        case CS_NOUN_PSYBASS_CUTOFF:     return "Psych Bass Cutoff Frequency"
        case CS_NOUN_PSYBASS_HARMONICS:  return "Psych Bass Harmonics"
        case CS_NOUN_PSYBASS_DRIVE:      return "Psych Bass Drive"
        case CS_NOUN_PSYBASS_CHARACTER:  return "Psych Bass Character"
        case CS_NOUN_PSYBASS_ORIGINAL:   return "Psych Bass Original Level"
        case CS_NOUN_SUBHARM:            return "Subharmonic Synthesizer"
        case CS_NOUN_SUBHARM_LOW:        return "Subharm 24-36 Hz Level"
        case CS_NOUN_SUBHARM_HIGH:       return "Subharm 36-56 Hz Level"
        case CS_NOUN_SUBHARM_TOP:        return "Subharm 56-80 Hz Level"
        case CS_NOUN_SUBHARM_BOOST:      return "Subharm LF Boost"
        case CS_NOUN_SUBHARM_SELECT:     return "Subharm Selectivity"
        case CS_NOUN_SUBHARM_DEPTH:      return "Subharm Selectivity Depth"
        case CS_NOUN_SUBHARM_HOLD:       return "Subharm Selectivity Hold"
        case CS_NOUN_SUBHARM_CEILING:    return "Subharm Sub Ceiling"
        case CS_NOUN_SUBHARM_LINK:       return "Subharm Pair Link"
        case CS_NOUN_SUBHARM_SOLO:       return "Subharm Solo"
        case CS_NOUN_TUBE:               return "Tube Modeller"
        case CS_NOUN_TUBE_DRIVE:         return "Tube Drive"
        case CS_NOUN_TUBE_TYPE:          return "Tube Type"
        case CS_NOUN_TUBE_MIX:           return "Tube Mix"
        case CS_NOUN_LIMITER:            return "Output Limiter"
        case CS_NOUN_LIMITER_THRESHOLD:  return "Limiter Threshold"
        case CS_NOUN_LIMITER_RELEASE:    return "Limiter Release"
        case CS_NOUN_LIMITER_LINK:       return "Limiter Link Group"
        case CS_NOUN_LIMITER_GR:         return "Limiter Gain Reduction"
        case CS_NOUN_OUTPUT_DELAY:       return "Output Delay"
        case CS_NOUN_OUTPUT_LATENCY:     return "Target Latency"
        case CS_NOUN_PRESET_RELOAD:      return "Preset Reload"
        case CS_NOUN_LOUDNESS_SPL:       return "Loudness Reference SPL"
        case CS_NOUN_LOUDNESS_INTENSITY: return "Loudness Intensity"
        case CS_NOUN_TONE:               return "Tone"
        case CS_NOUN_TONE_BASS:          return "Tone Bass"
        case CS_NOUN_TONE_TREBLE:        return "Tone Treble"
        case CS_NOUN_TONE_TILT:          return "Tone Tilt"
        case CS_NOUN_TONE_MODE:          return "Tone Mode"
        case CS_NOUN_INPUT_LEVEL_MAX:    return "Input Signal Level"
        case CS_NOUN_MACRO:              return indicator ? "Running Automation" : "Run Automation"
        case CS_NOUN_CPU_LOAD:           return "CPU Load"
        case CS_NOUN_DISPLAY_PAGE:       return "Show Page"
        case CS_NOUN_DISPLAY_EDIT:       return "Allow Editing"
        case CS_NOUN_PAGE_VALUE:         return "Browse/Adjust"
        // Named after what they do, not what they are: "Aux Output" would be a
        // second word for the target the picker already shows.
        case CS_NOUN_AUX:                return "Aux Switch"
        case CS_NOUN_AUX_LEVEL:          return "Aux Level"
        case CS_NOUN_BT_PLAY:            return "Bluetooth Play"
        case CS_NOUN_BT_PAUSE:           return "Bluetooth Pause"
        case CS_NOUN_BT_STOP:            return "Bluetooth Stop"
        case CS_NOUN_BT_NEXT:            return "Bluetooth Next Track"
        case CS_NOUN_BT_PREV:            return "Bluetooth Previous Track"
        case CS_NOUN_BT_PLAY_PAUSE:      return "Bluetooth Play/Pause"
        case CS_NOUN_BT_TITLE:           return "Bluetooth Title"
        case CS_NOUN_BT_ARTIST:          return "Bluetooth Artist"
        case CS_NOUN_BT_ALBUM:           return "Bluetooth Album"
        case CS_NOUN_BT_PLAYING:         return "Bluetooth Playing State"
        case CS_NOUN_BT_PROGRESS:        return "Bluetooth Track Progress"
        case CS_NOUN_BT_NOW_PLAYING:     return "Bluetooth Now Playing"
        case CS_NOUN_BT_TRACK:           return "Bluetooth Track"
        // The enables carry the family name, like Loudness; submenus show "Enable/Disable".
        case CS_NOUN_WIFI_ENABLE:        return "Wi-Fi"
        case CS_NOUN_BT_ENABLE:          return "Bluetooth"
        case CS_NOUN_AIRPLAY_ENABLE:     return "AirPlay"
        case CS_NOUN_WIFI_STATUS:        return "Wi-Fi Status"
        case CS_NOUN_WIFI_IP:            return "Wi-Fi IP Address"
        case CS_NOUN_WIFI_RSSI:          return "Wi-Fi Signal"
        case CS_NOUN_WIFI_CONNECTED:     return "Wi-Fi Connected"
        case CS_NOUN_BT_STREAM:          return "Bluetooth Stream"
        case CS_NOUN_BT_BITRATE:         return "Bluetooth Bitrate"
        case CS_NOUN_BT_SIGNAL:          return "Bluetooth Signal"
        case CS_NOUN_BT_BUFFER:          return "Bluetooth Buffer"
        case CS_NOUN_AIRPLAY_STREAM:     return "AirPlay Stream"
        case CS_NOUN_AIRPLAY_BITRATE:    return "AirPlay Bitrate"
        case CS_NOUN_SPDIF_FORMAT:       return "S/PDIF Format"
        case CS_NOUN_BT_CONNECTED:       return "Bluetooth Connected"
        case CS_NOUN_PRESET_PREVIOUS:    return "Previous Preset"
        // Not "Automations": beside "Run Automation" in one menu it would read as the same thing.
        case CS_NOUN_AUTOMATION_ARM:     return "Automatic Runs"
        default:                         return "Parameter \(noun)"
        }
    }

    /// What a Bluetooth transport trigger sends, for the binding and macro
    /// summaries ("Press to send Next Track to the Bluetooth device.").
    static func btTransportCommand(_ noun: Int) -> String? {
        switch noun {
        case CS_NOUN_BT_PLAY:       return "Play"
        case CS_NOUN_BT_PAUSE:      return "Pause"
        case CS_NOUN_BT_STOP:       return "Stop"
        case CS_NOUN_BT_NEXT:       return "Next Track"
        case CS_NOUN_BT_PREV:       return "Previous Track"
        case CS_NOUN_BT_PLAY_PAUSE: return "Play/Pause"
        default:                    return nil
        }
    }

    /// Nouns a control or macro step with the given action mask can drive.
    static func bindableNouns(_ descs: [CsNounDesc], actions mask: UInt16) -> [Int] {
        descs.indices.filter { descs[$0].isBindable && (descs[$0].actions & mask) != 0 }
    }

    /// Nouns an automation can watch: those an indicator can show, less the running
    /// macro, which the firmware refuses in a term.
    static func automationNouns(_ descs: [CsNounDesc]) -> [Int] {
        let readable = CS_ACT_BIT(CS_ACT_IND_EQUALS) | CS_ACT_BIT(CS_ACT_IND_ABOVE) | CS_ACT_BIT(CS_ACT_IND_LEVEL)
        return bindableNouns(descs, actions: readable).filter { $0 != CS_NOUN_MACRO }
    }

    /// `groups(of:)` with the families automations are usually about first.
    static func automationGroups(of valid: [Int]) -> [(cat: CsNounCategory, nouns: [Int])] {
        let first = ["Status", "Device", "Bluetooth", "Wi-Fi", "AirPlay", "Volume & Mute"]
        let all = groups(of: valid)
        return first.compactMap { name in all.first { $0.cat.name == name } } + all.filter { !first.contains($0.cat.name) }
    }

    /// Nouns a display page can show: every displayable noun but the three
    /// display nouns and the trigger-only ones, which have no value to show.
    /// MACRO stays (its live read is the running macro).
    static func displayPageNouns(_ descs: [CsNounDesc]) -> [Int] {
        descs.indices.filter { n in
            descs[n].isDisplayable && descs[n].actions != CS_ACT_BIT(CS_ACT_TRIGGER)
                && n != CS_NOUN_DISPLAY_PAGE && n != CS_NOUN_DISPLAY_EDIT
                && n != CS_NOUN_PAGE_VALUE
        }
    }

    /// The page picker's button title.  A stored page may hold a noun the list
    /// no longer offers; it still reads by name so the user can see and replace it.
    static func displayPageNounLabel(_ noun: Int) -> String {
        nounName(noun, indicator: false).replacingOccurrences(of: "Frequency", with: "Freq")
    }

    /// The noun whose range a page's bar plots.  Now Playing borrows the track
    /// progress (firmware `disp_bar_noun()`); its descriptor cannot say so.
    static func barNoun(_ noun: Int, _ descs: [CsNounDesc]) -> Int {
        if noun == CS_NOUN_BT_NOW_PLAYING, descs.indices.contains(noun),
           descs[noun].kind == CS_KIND_TEXT, descs[noun].isDisplayable {
            return CS_NOUN_BT_PROGRESS
        }
        return noun
    }

    /// Whether a page may be drawn as the overview (caps v31): the two volumes only.
    static func overviewAllowed(_ noun: Int) -> Bool {
        noun == CS_NOUN_USER_VOLUME || noun == CS_NOUN_MASTER_VOLUME
    }

    /// Whether a page may carry a level bar (caps v13): the firmware accepts it
    /// only when the bar noun is continuous with a non-empty range.
    static func barAllowed(_ noun: Int, _ descs: [CsNounDesc], barSupported: Bool) -> Bool {
        let bar = barNoun(noun, descs)
        guard barSupported, descs.indices.contains(bar) else { return false }
        let nd = descs[bar]
        guard nd.kind == CS_KIND_CONTINUOUS else { return false }
        return csDecodeValue(nd.maxQ8, unit: nd.unit) > csDecodeValue(nd.minQ8, unit: nd.unit)
    }
}
