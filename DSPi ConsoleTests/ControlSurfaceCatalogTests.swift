import XCTest
@testable import DSPi_Console

/// The noun catalogue against descriptors read from a caps v24 radio build (RP2040
/// Pico W bench unit, firmware e8a1eae), and the older tables derived from them.
final class ControlSurfaceCatalogTests: XCTestCase {

    static let capsHex = "18100b5e00000000bc02010040000100010001010200020000050100000d0100bc02010000000200000001000000010010080808"
    static let nounHex: [String] = [
        "00002f0c00c4000001000000", "00002f0c0081000001000000", "010070030000000000000000", "010070030000000000000000",
        "010070030000000000000000", "010070030000000000000000", "020a2e010000000000000001", "02072e010000000000000001",
        "010080010000000000000000", "010070030000000000000000", "010070030000000000000000", "02042e010000000000000000",
        "010070030000000000000000", "00002f0c0000006404000000", "02032e010000000000000000", "010070030000000000000000",
        "00002f0c00e8001801010200", "00002f0c00c4000c01020400", "010070030000000000020400", "010070030000000000020400",
        "00002f0c1400204e02040601", "00002f0c00e8001801040601", "00002f0c1a00000a03040601", "020b2e010000000000040601",
        "010070030000000000040601", "010070030000000000000000", "010080000000000000000000", "010000010000000000030600",
        "0000000c00c4000001030600", "010000010000000000000000", "020300010000000000000000", "010000010000000000000000",
        "010000000000000000000000", "010000010000000000000000", "010000010000000000000000", "010000000000000000000000",
        "020300000000000000000000", "020300000000000000000000", "000000000000006404000000", "000000000000006404000000",
        "0000000000f4000c01000000", "010070030000000000000000", "00002f0c1e002c0102000000", "00002f0c00e8000c01000000",
        "00002f0c0000001201000000", "00002f0c0000006404000000", "00002f0c00c4000001000000", "00002f0c0000001505020400",
        "010080000000000000000000", "00002f0c0028006401000000", "00002f0c0000007f04000000", "0000000c00c4000001000000",
        "020820010000000000000000", "0000000c0000006404000000", "02102e010000000000000000", "010070030000000000000000",
        "02011e000000000000000000", "010070030000000000000000", "00002f0c00e2000c01000000", "00002f0c00e2000c01000000",
        "00002f0c0000000601000000", "00002f0c00e2000c01000000", "02032e010000000000000000", "00002f0c0000006404000000",
        "00002f0c0032007f05000000", "00002f0c00d8000001000000", "010070030000000000000000", "010070030000000000000000",
        "010070030000000000051000", "00002f0c0000006404051000", "010070030000000000000000", "00002f0c00e2001801000000",
        "02112e010000000000000000", "00002f0c0000006404000000", "010070030000000000020400", "00002f0c00e2000001020400",
        "00002f0c0a00e80306020400", "02052e010000000000020400", "0000000c0000001e01020400", "010080000000000000000000",
        "02072e010000000000000001", "010080000000000000000000", "010080000000000000000000", "010080000000000000000000",
        "010080000000000000000000", "010080000000000000000000", "010080000000000000000000", "030000000000000000000002",
        "030000000000000000000002", "030000000000000000000002", "010000010000000000000000", "0000000c0000006404000000",
        "030000000000000000000002", "030000000000000000000002",
    ]

    static let bluetooth = Array(CS_NOUN_BT_PLAY...CS_NOUN_BT_TRACK)
    static let textNouns = [CS_NOUN_BT_TITLE, CS_NOUN_BT_ARTIST, CS_NOUN_BT_ALBUM,
                            CS_NOUN_BT_NOW_PLAYING, CS_NOUN_BT_TRACK]

    static func bytes(_ hex: String) -> Data {
        var d = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            d.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    static var caps: CsCapsHeader { CsCapsHeader.fromData(bytes(capsHex))! }
    static var v24Radio: [CsNounDesc] { nounHex.map { CsNounDesc.fromData(bytes($0))! } }
    /// A build without the radio serves the same rows with no actions and no display flag.
    static var v24NoRadio: [CsNounDesc] {
        var d = v24Radio
        for n in bluetooth { d[n].actions = 0; d[n].dflags &= ~CS_NDF_DISPLAY }
        return d
    }
    static var v23Radio: [CsNounDesc] { Array(v24Radio.prefix(CS_NOUN_BT_PLAY_PAUSE + 1)) }
    static var v23NoRadio: [CsNounDesc] { Array(v24NoRadio.prefix(CS_NOUN_BT_PLAY_PAUSE + 1)) }
    static var v22: [CsNounDesc] { Array(v24Radio.prefix(CS_NOUN_OUTPUT_LATENCY + 1)) }

    /// Every action mask a picker filters with: each component type, and a macro step.
    static var pickerMasks: [UInt16] {
        caps.types.map(\.actions) + [CS_MACRO_STEP_ACTIONS.reduce(UInt16(0)) { $0 | CS_ACT_BIT($1) }]
    }

    // The rules as they stood before caps v24, to show older tables are unaffected.
    /// The pre-v24 page rule, less the trigger-only nouns now hidden on every version.
    static func oldDisplayPageNouns(_ d: [CsNounDesc]) -> [Int] {
        d.indices.filter {
            d[$0].actions != 0 && d[$0].actions != CS_ACT_BIT(CS_ACT_TRIGGER)
                && $0 != CS_NOUN_DISPLAY_PAGE && $0 != CS_NOUN_DISPLAY_EDIT && $0 != CS_NOUN_PAGE_VALUE
        }
    }
    static func oldBindable(_ d: [CsNounDesc], _ mask: UInt16) -> [Int] {
        d.indices.filter { (d[$0].actions & mask) != 0 }
    }
    static func oldBar(_ n: Int, _ d: [CsNounDesc]) -> Bool {
        guard d.indices.contains(n), d[n].kind == CS_KIND_CONTINUOUS else { return false }
        return csDecodeValue(d[n].maxQ8, unit: d[n].unit) > csDecodeValue(d[n].minQ8, unit: d[n].unit)
    }

    func testFixtureIsCapsV24AndNumberingMatchesFirmware() {
        XCTAssertEqual(Self.caps.capsVersion, 24)
        XCTAssertEqual(Int(Self.caps.nounCount), 94)
        XCTAssertEqual(Self.v24Radio.count, 94)
        XCTAssertEqual(CS_KIND_TEXT, 3)
        XCTAssertEqual(CS_NDF_DISPLAY, 0x02)
        XCTAssertEqual([CS_NOUN_BT_PLAY, CS_NOUN_BT_PAUSE, CS_NOUN_BT_STOP, CS_NOUN_BT_NEXT,
                        CS_NOUN_BT_PREV, CS_NOUN_BT_PLAY_PAUSE, CS_NOUN_BT_TITLE, CS_NOUN_BT_ARTIST,
                        CS_NOUN_BT_ALBUM, CS_NOUN_BT_PLAYING, CS_NOUN_BT_PROGRESS,
                        CS_NOUN_BT_NOW_PLAYING, CS_NOUN_BT_TRACK], Array(81...93))
    }

    func testEveryNounThroughV24IsNamedAndGroupedOnce() {
        for n in 0..<Self.v24Radio.count {
            for indicator in [false, true] {
                let name = CsCatalog.nounName(n, indicator: indicator)
                XCTAssertFalse(name.hasPrefix("Parameter"), "noun \(n) has no name")
                XCTAssertFalse(name.contains("\u{2014}"), "noun \(n) name has an em-dash")
            }
            let homes = CsCatalog.categories.filter { $0.nouns.contains(n) }.map(\.name)
            XCTAssertEqual(homes.count, 1, "noun \(n) is in \(homes)")
        }
        let groups = CsCatalog.groups(of: Array(Self.v24Radio.indices))
        XCTAssertFalse(groups.contains { $0.cat.name == "Other" })
        XCTAssertEqual(Set(groups.first { $0.cat.name == "Bluetooth" }?.nouns ?? []), Set(Self.bluetooth))
    }

    /// Trigger-only nouns have no value to show, so the page picker drops them.
    func testTriggerOnlyNounsAreNotPages() {
        let d = Self.v24Radio
        let pages = Set(CsCatalog.displayPageNouns(d))
        let hidden = d.indices.filter { d[$0].isDisplayable && !pages.contains($0) }
        XCTAssertEqual(hidden, [CS_NOUN_DAC_MUTE_TEST, CS_NOUN_PRESET_RELOAD, CS_NOUN_DISPLAY_PAGE,
                                CS_NOUN_DISPLAY_EDIT, CS_NOUN_PAGE_VALUE, CS_NOUN_PRESET_SAVE]
                               + Array(CS_NOUN_BT_PLAY...CS_NOUN_BT_PLAY_PAUSE))
        // Clipping clears by trigger but also lights an LED, so it stays a page.
        XCTAssertEqual(d[CS_NOUN_CLIP].actions, CS_ACT_BIT(CS_ACT_TRIGGER) | CS_ACT_BIT(CS_ACT_IND_EQUALS))
        XCTAssertTrue(pages.contains(CS_NOUN_CLIP))
        // Hidden on every caps version, the v22 table included.
        XCTAssertFalse(CsCatalog.displayPageNouns(Self.v22).contains(CS_NOUN_PRESET_SAVE))
    }

    /// A page stored before the rule keeps its noun: the picker title still names it.
    func testStoredTriggerPageStillReadsByName() {
        XCTAssertEqual(CsCatalog.displayPageNounLabel(CS_NOUN_PRESET_SAVE), "Save Preset")
        XCTAssertEqual(CsCatalog.displayPageNounLabel(CS_NOUN_BT_PLAY), "Bluetooth Play")
        XCTAssertEqual(CsCatalog.displayPageNounLabel(CS_NOUN_FILTER_FREQ), "Filter Freq")
        XCTAssertFalse(CsCatalog.displayPageNouns(Self.v24Radio).contains(CS_NOUN_BT_PLAY))
    }

    func testTextNounsDecodeAsDisplayOnly() {
        let d = Self.v24Radio
        for n in Self.textNouns {
            XCTAssertEqual(d[n].kind, CS_KIND_TEXT, "noun \(n)")
            XCTAssertEqual(d[n].actions, 0, "noun \(n)")
            XCTAssertTrue(d[n].isDisplayable, "noun \(n)")
            XCTAssertFalse(d[n].isBindable, "noun \(n)")
        }
        // Text stays out of the value editors even if a firmware ever gave it actions.
        XCTAssertFalse(CsNounDesc(kind: CS_KIND_TEXT, actions: CS_ACT_BIT(CS_ACT_TRIGGER)).isBindable)
        XCTAssertTrue(d[CS_NOUN_BT_PLAYING].isBindable)
        XCTAssertTrue(d[CS_NOUN_BT_PROGRESS].isBindable)
    }

    func testBindingIndicatorAndMacroPickersNeverOfferTextNouns() {
        let d = Self.v24Radio
        for mask in Self.pickerMasks {
            let offered = Set(CsCatalog.bindableNouns(d, actions: mask))
            XCTAssertTrue(offered.isDisjoint(with: Self.textNouns), "mask 0x\(String(mask, radix: 16))")
        }
        let types = Self.caps.types
        let button = Set(CsCatalog.bindableNouns(d, actions: types[CS_TYPE_BUTTON].actions))
        XCTAssertTrue(button.isSuperset(of: CS_NOUN_BT_PLAY...CS_NOUN_BT_PLAY_PAUSE))
        let led = Set(CsCatalog.bindableNouns(d, actions: types[CS_TYPE_LED].actions))
        XCTAssertTrue(led.contains(CS_NOUN_BT_PLAYING))
        let pwm = Set(CsCatalog.bindableNouns(d, actions: types[CS_TYPE_LED_PWM].actions))
        XCTAssertTrue(pwm.contains(CS_NOUN_BT_PROGRESS))
    }

    func testDisplayPagePickerOffersBluetoothItems() {
        let pages = Set(CsCatalog.displayPageNouns(Self.v24Radio))
        XCTAssertTrue(pages.isSuperset(of: CS_NOUN_BT_TITLE...CS_NOUN_BT_TRACK))
        XCTAssertFalse(pages.contains(CS_NOUN_DISPLAY_PAGE))
        XCTAssertFalse(pages.contains(CS_NOUN_DISPLAY_EDIT))
        XCTAssertFalse(pages.contains(CS_NOUN_PAGE_VALUE))
    }

    /// Firmware rule: a bar needs a numeric span, and Now Playing borrows the track progress.
    func testBarOnlyOnProgressAndNowPlaying() {
        let d = Self.v24Radio
        XCTAssertTrue(CsCatalog.barAllowed(CS_NOUN_BT_PROGRESS, d, barSupported: true))
        XCTAssertTrue(CsCatalog.barAllowed(CS_NOUN_BT_NOW_PLAYING, d, barSupported: true))
        for n in [CS_NOUN_BT_TITLE, CS_NOUN_BT_ARTIST, CS_NOUN_BT_ALBUM, CS_NOUN_BT_TRACK,
                  CS_NOUN_BT_PLAYING, CS_NOUN_BT_PLAY] {
            XCTAssertFalse(CsCatalog.barAllowed(n, d, barSupported: true), "noun \(n)")
        }
        XCTAssertFalse(CsCatalog.barAllowed(CS_NOUN_BT_NOW_PLAYING, d, barSupported: false))
        XCTAssertTrue(CsCatalog.barAllowed(CS_NOUN_USER_VOLUME, d, barSupported: true))
        XCTAssertFalse(CsCatalog.barAllowed(CS_NOUN_BT_NOW_PLAYING, Self.v24NoRadio, barSupported: true))
    }

    func testOlderAndNonRadioTablesBehaveAsBefore() {
        let tables: [(String, [CsNounDesc])] = [("v22", Self.v22), ("v23 radio", Self.v23Radio),
                                                ("v23 no radio", Self.v23NoRadio),
                                                ("v24 no radio", Self.v24NoRadio)]
        for (label, d) in tables {
            XCTAssertEqual(CsCatalog.displayPageNouns(d), Self.oldDisplayPageNouns(d), label)
            for mask in Self.pickerMasks {
                XCTAssertEqual(CsCatalog.bindableNouns(d, actions: mask), Self.oldBindable(d, mask), label)
            }
            for n in d.indices {
                XCTAssertEqual(CsCatalog.barAllowed(n, d, barSupported: true), Self.oldBar(n, d), "\(label) noun \(n)")
            }
        }
        // Without the radio no Bluetooth item reaches any picker.
        for d in [Self.v23NoRadio, Self.v24NoRadio] {
            XCTAssertTrue(Set(CsCatalog.displayPageNouns(d)).isDisjoint(with: Self.bluetooth))
            for mask in Self.pickerMasks {
                XCTAssertTrue(Set(CsCatalog.bindableNouns(d, actions: mask)).isDisjoint(with: Self.bluetooth))
            }
        }
        XCTAssertTrue(CsCatalog.displayPageNouns(Self.v22).allSatisfy { $0 < CS_NOUN_BT_PLAY })
    }

    // Caps v25/v26 rows as control_surfaces_nouns.c serves them, appended to the v24 capture.
    static let storedBool = CS_ACT_BIT(CS_ACT_TOGGLE) | CS_ACT_BIT(CS_ACT_SET)
        | CS_ACT_BIT(CS_ACT_FOLLOW) | CS_ACT_BIT(CS_ACT_IND_EQUALS)
    static let contRO = CS_ACT_BIT(CS_ACT_IND_ABOVE) | CS_ACT_BIT(CS_ACT_IND_LEVEL)
    static let text = CsNounDesc(kind: CS_KIND_TEXT, dflags: CS_NDF_DISPLAY)
    static func meter(_ lo: Int16, _ hi: Int16, _ unit: UInt8) -> CsNounDesc {
        CsNounDesc(kind: CS_KIND_CONTINUOUS, actions: contRO, minQ8: lo, maxQ8: hi, unit: unit)
    }
    static var v26Radio: [CsNounDesc] {
        v24Radio + [
            text, text,                                                     // 94 WIFI_STATUS, 95 WIFI_IP
            meter(-100 * 256, -20 * 256, CS_UNIT_DB),                       // 96 WIFI_RSSI
            CsNounDesc(kind: CS_KIND_BOOL, actions: CS_ACT_BIT(CS_ACT_IND_EQUALS)), // 97
            CsNounDesc(kind: CS_KIND_BOOL, actions: storedBool),            // 98 WIFI_ENABLE
            CsNounDesc(kind: CS_KIND_BOOL, actions: storedBool),            // 99 BT_ENABLE
            CsNounDesc(kind: CS_KIND_BOOL, actions: storedBool),            // 100 AIRPLAY_ENABLE
            text,                                                           // 101 BT_STREAM
            meter(0, 1000, CS_UNIT_KBPS),                                   // 102 BT_BITRATE
            meter(-100 * 256, -20 * 256, CS_UNIT_DB),                       // 103 BT_SIGNAL
            meter(1, 500, CS_UNIT_MS_LOG),                                  // 104 BT_BUFFER
            text,                                                           // 105 AIRPLAY_STREAM
            meter(0, 2000, CS_UNIT_KBPS),                                   // 106 AIRPLAY_BITRATE
        ]
    }
    static let airplay = [CS_NOUN_AIRPLAY_ENABLE, CS_NOUN_AIRPLAY_STREAM, CS_NOUN_AIRPLAY_BITRATE]
    static let streamNouns = Array(CS_NOUN_BT_STREAM...CS_NOUN_AIRPLAY_BITRATE)
    static let meters = [CS_NOUN_BT_BITRATE, CS_NOUN_BT_SIGNAL, CS_NOUN_BT_BUFFER, CS_NOUN_AIRPLAY_BITRATE]
    /// A radio image built without AirPlay: those three rows read all zero.
    static var v26NoAirPlay: [CsNounDesc] {
        var d = v26Radio
        for n in airplay { d[n].actions = 0; d[n].dflags = 0 }
        return d
    }
    static var v26NoRadio: [CsNounDesc] {
        var d = v26Radio
        for n in CS_NOUN_BT_PLAY...CS_NOUN_AIRPLAY_BITRATE { d[n].actions = 0; d[n].dflags &= ~CS_NDF_DISPLAY }
        return d
    }
    static var v25Radio: [CsNounDesc] { Array(v26Radio.prefix(CS_NOUN_AIRPLAY_ENABLE + 1)) }

    func testV25V26NumberingMatchesFirmware() {
        XCTAssertEqual(Array(CS_NOUN_WIFI_STATUS...CS_NOUN_AIRPLAY_ENABLE), Array(94...100))
        XCTAssertEqual([CS_NOUN_WIFI_STATUS, CS_NOUN_WIFI_IP, CS_NOUN_WIFI_RSSI, CS_NOUN_WIFI_CONNECTED,
                        CS_NOUN_WIFI_ENABLE, CS_NOUN_BT_ENABLE, CS_NOUN_AIRPLAY_ENABLE, CS_NOUN_BT_STREAM,
                        CS_NOUN_BT_BITRATE, CS_NOUN_BT_SIGNAL, CS_NOUN_BT_BUFFER, CS_NOUN_AIRPLAY_STREAM,
                        CS_NOUN_AIRPLAY_BITRATE], Array(94...106))
        XCTAssertEqual(Self.v26Radio.count, 107)
        XCTAssertEqual(Self.v25Radio.count, 101)
    }

    func testEveryNounThroughV26IsNamedAndGroupedOnce() {
        for n in 0..<Self.v26Radio.count {
            for indicator in [false, true] {
                let name = CsCatalog.nounName(n, indicator: indicator)
                XCTAssertFalse(name.hasPrefix("Parameter"), "noun \(n) has no name")
                XCTAssertFalse(name.contains("\u{2014}"), "noun \(n) name has an em-dash")
            }
            let homes = CsCatalog.categories.filter { $0.nouns.contains(n) }.map(\.name)
            XCTAssertEqual(homes.count, 1, "noun \(n) is in \(homes)")
        }
        let groups = CsCatalog.groups(of: Array(Self.v26Radio.indices))
        XCTAssertFalse(groups.contains { $0.cat.name == "Other" })
        XCTAssertEqual(CsCatalog.nounName(CS_NOUN_BT_STREAM, indicator: false), "Bluetooth Stream")
        XCTAssertEqual(CsCatalog.nounName(CS_NOUN_BT_BITRATE, indicator: false), "Bluetooth Bitrate")
        XCTAssertEqual(CsCatalog.nounName(CS_NOUN_BT_SIGNAL, indicator: true), "Bluetooth Signal")
        XCTAssertEqual(CsCatalog.nounName(CS_NOUN_BT_BUFFER, indicator: false), "Bluetooth Buffer")
        XCTAssertEqual(CsCatalog.nounName(CS_NOUN_AIRPLAY_STREAM, indicator: false), "AirPlay Stream")
        XCTAssertEqual(CsCatalog.nounName(CS_NOUN_AIRPLAY_BITRATE, indicator: false), "AirPlay Bitrate")
        let bt = groups.first { $0.cat.name == "Bluetooth" }
        XCTAssertEqual(bt?.cat.enableNoun, CS_NOUN_BT_ENABLE)
        XCTAssertTrue(Set(bt?.nouns ?? []).isSuperset(of: CS_NOUN_BT_STREAM...CS_NOUN_BT_BUFFER))
        XCTAssertEqual(groups.first { $0.cat.name == "AirPlay" }?.nouns, Self.airplay)
    }

    func testStreamPagesOfferedOnV26RadioWithBarsOnTheMetersOnly() {
        let d = Self.v26Radio
        let pages = Set(CsCatalog.displayPageNouns(d))
        XCTAssertTrue(pages.isSuperset(of: Self.streamNouns))
        XCTAssertTrue(pages.isSuperset(of: CS_NOUN_WIFI_STATUS...CS_NOUN_AIRPLAY_ENABLE))
        for n in Self.meters + [CS_NOUN_WIFI_RSSI] {
            XCTAssertTrue(CsCatalog.barAllowed(n, d, barSupported: true), "noun \(n)")
        }
        for n in [CS_NOUN_BT_STREAM, CS_NOUN_AIRPLAY_STREAM, CS_NOUN_WIFI_STATUS, CS_NOUN_WIFI_IP,
                  CS_NOUN_WIFI_CONNECTED, CS_NOUN_BT_ENABLE] {
            XCTAssertFalse(CsCatalog.barAllowed(n, d, barSupported: true), "noun \(n)")
        }
        XCTAssertFalse(CsCatalog.barAllowed(CS_NOUN_BT_BITRATE, d, barSupported: false))
    }

    /// The meters are read-only: indicators may watch them, nothing may drive them.
    func testStreamNounsReachOnlyIndicatorPickers() {
        let d = Self.v26Radio
        let types = Self.caps.types
        for t in [CS_TYPE_BUTTON, CS_TYPE_SWITCH, CS_TYPE_POT, CS_TYPE_ENCODER] {
            let offered = Set(CsCatalog.bindableNouns(d, actions: types[t].actions))
            XCTAssertTrue(offered.isDisjoint(with: Self.streamNouns), "type \(t)")
        }
        let macro = CS_MACRO_STEP_ACTIONS.reduce(UInt16(0)) { $0 | CS_ACT_BIT($1) }
        XCTAssertTrue(Set(CsCatalog.bindableNouns(d, actions: macro)).isDisjoint(with: Self.streamNouns))
        let pwm = Set(CsCatalog.bindableNouns(d, actions: types[CS_TYPE_LED_PWM].actions))
        XCTAssertTrue(pwm.isSuperset(of: Self.meters))
        for mask in Self.pickerMasks {
            let offered = Set(CsCatalog.bindableNouns(d, actions: mask))
            XCTAssertFalse(offered.contains(CS_NOUN_BT_STREAM))
            XCTAssertFalse(offered.contains(CS_NOUN_AIRPLAY_STREAM))
        }
    }

    /// A v25 device has no rows past 100, and a noun with no actions and no
    /// display flag (no radio, no AirPlay) reaches no picker.
    func testStreamNounsGatedByDeviceTable() {
        func everything(_ d: [CsNounDesc]) -> Set<Int> {
            var s = Set(CsCatalog.displayPageNouns(d))
            for mask in Self.pickerMasks { s.formUnion(CsCatalog.bindableNouns(d, actions: mask)) }
            return s
        }
        XCTAssertTrue(everything(Self.v25Radio).allSatisfy { $0 <= CS_NOUN_AIRPLAY_ENABLE })
        XCTAssertTrue(everything(Self.v25Radio).contains(CS_NOUN_WIFI_STATUS))
        let noAirPlay = everything(Self.v26NoAirPlay)
        XCTAssertTrue(noAirPlay.isDisjoint(with: Self.airplay))
        XCTAssertTrue(noAirPlay.isSuperset(of: CS_NOUN_BT_STREAM...CS_NOUN_BT_BUFFER))
        XCTAssertTrue(everything(Self.v26NoRadio).isDisjoint(with: CS_NOUN_BT_PLAY...CS_NOUN_AIRPLAY_BITRATE))
        XCTAssertTrue(everything(Self.v24Radio).allSatisfy { $0 < CS_NOUN_WIFI_STATUS })
    }

    func testTransportTriggersNameTheirCommand() {
        XCTAssertEqual((CS_NOUN_BT_PLAY...CS_NOUN_BT_PLAY_PAUSE).compactMap(CsCatalog.btTransportCommand),
                       ["Play", "Pause", "Stop", "Next Track", "Previous Track", "Play/Pause"])
        XCTAssertNil(CsCatalog.btTransportCommand(CS_NOUN_BT_TITLE))
        XCTAssertNil(CsCatalog.btTransportCommand(CS_NOUN_PRESET_SAVE))
    }

    /// Byte 10 is the text scroll step (caps v24); byte 11 stays reserved.
    func testDisplayCfgCarriesScrollStepThroughARewrite() {
        var raw = ControlSurfaceCatalogTests.bytes("01023200140080036400" + "1900")
        guard var cfg = CsDisplayCfg.fromData(raw) else { return XCTFail("parse") }
        XCTAssertEqual(cfg.scrollStep, 25)
        cfg.brightness = 200   // an unrelated edit must keep the other host's value
        XCTAssertEqual(cfg.toData()[10], 25)
        XCTAssertEqual(cfg.toData()[11], 0)
        raw[11] = 0x7F
        XCTAssertEqual(CsDisplayCfg.fromData(raw)?.toData()[11], 0)
        XCTAssertEqual(CsDisplayCfg().toData()[10], 0)
    }

    func testScrollStepChoicesAndLabels() {
        XCTAssertTrue(CsDisplayCfg.scrollStepChoices.allSatisfy { $0 == 0 || (10...250).contains($0) })
        XCTAssertEqual(CsDisplayCfg.scrollStepLabel(0), "Default (350 ms)")
        XCTAssertEqual(CsDisplayCfg.scrollStepLabel(10), "100 ms")
        XCTAssertEqual(CsDisplayCfg.scrollStepLabel(37), "370 ms")
        XCTAssertEqual(CsDisplayCfg.scrollStepLabel(100), "1 s")
        XCTAssertEqual(CsDisplayCfg.scrollStepLabel(150), "1.5 s")
        XCTAssertEqual(CsDisplayCfg.scrollStepLabel(250), "2.5 s")
        for step in CsDisplayCfg.scrollStepChoices {
            XCTAssertFalse(CsDisplayCfg.scrollStepLabel(step).contains("\u{2014}"))
        }
    }

    /// 4 bytes, caps v31: 10 s units, minutes, flags, reserved.
    func testDisplayPowerRoundTripsAndKeepsReservedZero() {
        let raw = Data([3, 10, CS_DPWR_DIM_PLAYING | CS_DPWR_HOST_SLEEP, 0])
        XCTAssertEqual(CsDisplayPower.fromData(raw), CsDisplayPower(dimAfter: 3, offAfter: 10, flags: 3))
        XCTAssertEqual(CsDisplayPower.fromData(raw)?.toData(), raw)
        XCTAssertEqual(CsDisplayPower.fromData(Data([3, 10, 3, 0x7F]))?.toData()[3], 0)
        XCTAssertEqual(CsDisplayPower().toData(), Data(count: Int(CS_DISPLAY_POWER_LEN)))
        XCTAssertNil(CsDisplayPower.fromData(Data([3, 10, 3])))
    }

    func testDisplayPowerLabels() {
        XCTAssertEqual(CsDisplayPower.dimLabel(0), "Never")
        XCTAssertEqual(CsDisplayPower.dimLabel(3), "30 s")
        XCTAssertEqual(CsDisplayPower.dimLabel(6), "1 min")
        XCTAssertEqual(CsDisplayPower.dimLabel(9), "1 min 30 s")
        XCTAssertEqual(CsDisplayPower.dimLabel(255), "42 min 30 s")
        XCTAssertEqual(CsDisplayPower.offLabel(0), "Never")
        XCTAssertEqual(CsDisplayPower.offLabel(10), "10 min")
        XCTAssertEqual(CsDisplayPower.offLabel(120), "2 h")
        XCTAssertEqual(CsDisplayPower.offLabel(255), "4 h 15 min")
        for choices in [CsDisplayPower.dimChoices, CsDisplayPower.offChoices] {
            XCTAssertEqual(choices, Array(Set(choices)).sorted())
            XCTAssertEqual(choices.first, 0)
        }
    }

    func testDisplayPowerNeedsCapsV31AndADisplay() {
        let vm = DSPViewModel()
        var c = Self.caps
        c.capsVersion = 30
        vm.csCaps = c
        XCTAssertFalse(vm.csDisplayPowerSupported)
        XCTAssertNil(vm.controlsConfig.displayPower, "nothing to restore on older firmware")
        c.capsVersion = CS_DISPLAY_POWER_CAPS
        vm.csCaps = c
        vm.csDisplayPower.offAfter = 10
        XCTAssertTrue(vm.csDisplayPowerSupported)
        XCTAssertEqual(vm.controlsConfig.displayPower?.offAfter, 10)
        c.typeCount = UInt8(CS_TYPE_DISPLAY)
        vm.csCaps = c
        XCTAssertFalse(vm.csDisplayPowerSupported)
    }

    func testDisplayStatusReportsDimmedAndOff() {
        func status(_ flags: UInt8) -> CsDisplayStatus? { .fromData(Data([CS_DISP_STATE_LIVE, 0, flags, 6, 0, 0, 0, 0])) }
        XCTAssertEqual(status(0x04)?.isDimmed, true)
        XCTAssertEqual(status(0x04)?.isSwitchedOff, false)
        XCTAssertEqual(status(0x08)?.isSwitchedOff, true)
        XCTAssertEqual(status(0x03)?.isDimmed, false)
    }

    /// Shown only on caps v24 with text pages present (the radio build).
    func testScrollSpeedOnlyOnV24WithTextPages() {
        let vm = DSPViewModel()
        func caps(_ version: UInt8) -> CsCapsHeader {
            var c = Self.caps
            c.capsVersion = version
            return c
        }
        vm.csCaps = caps(24); vm.csNounDescs = Self.v24Radio
        XCTAssertTrue(vm.csDisplayScrollSupported)
        vm.csNounDescs = Self.v24NoRadio
        XCTAssertFalse(vm.csDisplayScrollSupported)
        vm.csCaps = caps(23); vm.csNounDescs = Self.v23Radio
        XCTAssertFalse(vm.csDisplayScrollSupported)
        vm.csCaps = caps(22); vm.csNounDescs = Self.v22
        XCTAssertFalse(vm.csDisplayScrollSupported)
    }
}
