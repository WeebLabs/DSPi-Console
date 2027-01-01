import XCTest
@testable import DSPi_Console

/// Pure-logic tests for File > Back Up Device / Restore Device from Backup.
/// No device needed, and nothing here touches one: the restore engine itself
/// writes flash, so only its planning and filtering are tested.
final class DeviceBackupTests: XCTestCase {

    // MARK: Fixtures

    private func sampleBackup() -> DeviceBackup {
        var b = DeviceBackup()
        b.meta.savedUtc = "2026-12-10T10:00:00Z"
        b.meta.platform = "RP2350"
        b.meta.firmwareVersion = "1.1.7"
        b.meta.wireFormatVersion = 36
        b.device.name = "Living Room"
        b.device.inputSourceNames = [.init(source: 0, name: "Mac"), .init(source: 1, name: "TV")]
        b.device.startupMode = 1
        b.device.defaultSlot = 2
        b.device.activeSlot = 1
        b.device.masterVolumeDb = -12.5
        b.device.startupVolume = StartupVolume(fixed: true, db: -30)
        b.device.savePolicy = SavePolicy(atSilence: true, seconds: 10)
        b.device.outputConfig = .init()
        b.device.outputLatencyId = 2

        var doc = PresetDocument()
        doc.meta.name = "Movies"
        var band = PresetDocument.BandBlock()
        band.type = FilterType.peaking.rawValue
        band.freqHz = 1000
        band.gain = -3
        var ch = PresetDocument.ChannelBlock()
        ch.channelId = PresetChannelID.id(forInput: 0)
        ch.inputIndex = 0
        ch.eq = [band]
        doc.channels = [ch]
        b.presets = [
            .init(slot: 3, name: "Music", document: doc),
            .init(slot: 1, name: "Movies", document: doc),
            .init(slot: 0, name: "Flat", document: doc),
        ]

        var cs = DeviceBackup.ControlSurfacesBlock()
        cs.capsVersion = Int(CS_CHANNEL_MASK_CAPS)
        var binding = CsBinding()
        binding.type = UInt8(CS_TYPE_BUTTON)
        binding.noun = 1
        binding.action = UInt8(CS_ACT_TOGGLE)
        binding.gpio0 = 3
        cs.bindings = [binding.toData().hexString]
        cs.names = ["Mute"]
        b.controlSurfaces = cs

        var ci = DeviceBackup.ControlInterfacesBlock()
        ci.uart = UartCtrlConfig().toData().hexString
        b.controlInterfaces = ci

        var w = DeviceBackup.WirelessBlock()
        w.bluetoothConfig = 0x07
        b.wireless = w
        return b
    }

    private func caps(version: UInt8 = CS_CHANNEL_MASK_CAPS, typeCount: Int = 11, maxBindings: UInt8 = 16,
                      nounCount: Int = 60, ir: UInt8 = 16, macros: UInt8 = 8,
                      steps: UInt8 = 8, pages: UInt8 = 16,
                      inputs: Int = 8, outputs: Int = 8) -> CsRestoreCaps {
        var h = CsCapsHeader()
        h.capsVersion = version
        h.maxBindings = maxBindings
        h.typeCount = UInt8(typeCount)
        h.nounCount = UInt8(nounCount)
        h.types = (0..<typeCount).map { _ in CsTypeDesc(actions: 0x0FFF, pinCount: 1, pinClass: 0) }
        h.maxIrCommands = ir
        h.maxMacros = macros
        h.maxMacroSteps = steps
        var noun = CsNounDesc()
        noun.kind = 0
        noun.actions = 0x0FFF
        noun.dflags = CS_NDF_DISPLAY
        return CsRestoreCaps(caps: h, nouns: Array(repeating: noun, count: nounCount), displayMaxPages: pages,
                             inputCount: inputs, outputCount: outputs)
    }

    /// A block as this build writes one.
    private func newBlock() -> DeviceBackup.ControlSurfacesBlock {
        var block = DeviceBackup.ControlSurfacesBlock()
        block.capsVersion = Int(CS_CHANNEL_MASK_CAPS)
        return block
    }

    private func binding(type: Int, noun: UInt8 = 1, action: Int = CS_ACT_TOGGLE) -> CsBinding {
        var b = CsBinding()
        b.type = UInt8(type)
        b.noun = noun
        b.action = UInt8(action)
        return b
    }

    // MARK: File format

    func testBackupRoundTripsThroughJSON() throws {
        let original = sampleBackup()
        let data = try DeviceBackupFile.encode(original)
        let back = try DeviceBackupFile.decode(data)

        XCTAssertEqual(back.schema, DeviceBackup.currentSchema)
        XCTAssertEqual(back.meta.platform, "RP2350")
        XCTAssertEqual(back.device.name, "Living Room")
        XCTAssertEqual(back.device.inputSourceNames, original.device.inputSourceNames)
        XCTAssertEqual(back.device.activeSlot, 1)
        XCTAssertEqual(back.masterVolumeDb, -12.5)
        XCTAssertEqual(back.startupVolume, StartupVolume(fixed: true, db: -30))
        XCTAssertEqual(back.device.savePolicy, SavePolicy(atSilence: true, seconds: 10))
        XCTAssertEqual(back.presets.map(\.slot), [3, 1, 0])
        XCTAssertEqual(back.presets[0].name, "Music")
        XCTAssertEqual(back.presets[0].document.channels.first?.eq.first?.freqHz, 1000)
        XCTAssertEqual(back.controlSurfaces?.records(nouns: []).bindings.first?.record.gpio0, 3)
        XCTAssertEqual(back.controlSurfaces?.names, ["Mute"])
        XCTAssertEqual(back.controlInterfaces?.decodedUart, UartCtrlConfig())
        XCTAssertEqual(back.wireless?.bluetoothConfig, 0x07)
    }

    func testTopLevelKeysAndNoSecrets() throws {
        let json = try JSONSerialization.jsonObject(with: DeviceBackupFile.encode(sampleBackup())) as! [String: Any]
        XCTAssertEqual(Set(json.keys),
                       ["schema", "meta", "device", "presets", "controlSurfaces", "controlInterfaces", "wireless"])
        let wireless = json["wireless"] as! [String: Any]
        XCTAssertEqual(Set(wireless.keys), ["bluetoothConfig"])
        let text = String(decoding: try DeviceBackupFile.encode(sampleBackup()), as: UTF8.self).lowercased()
        XCTAssertFalse(text.contains("passphrase"))
        XCTAssertFalse(text.contains("token"))
    }

    func testMacroRecordRoundTripsAtFullLength() {
        var m = CsMacro()
        m.name = "Night"
        m.stepCount = 2
        m.steps[0].noun = 4
        m.steps[1].preDelay = 50
        let data = m.fullData()
        XCTAssertEqual(data.count, 132)
        XCTAssertEqual(CsMacro.fromData(data), m)
        XCTAssertEqual(Data(hex: data.hexString), data)
        XCTAssertNil(Data(hex: "abc"))
        XCTAssertNil(Data(hex: "zz"))
    }

    // MARK: Tolerant decoding

    func testUnknownKeysAndNewerSchemaAreRead() throws {
        let json = """
        {
          "schema": 7,
          "futureTopLevel": {"x": 1},
          "meta": {"savedUtc": "2030-01-01T00:00:00Z", "platform": "RP2350", "somethingNew": true},
          "device": {"name": "Den", "brandNewSetting": 5, "startupMode": 0},
          "presets": [
            {"slot": 2, "name": "A", "document": {"schemaVersion": 9, "channels": [], "newBlock": {}}, "extra": 1}
          ]
        }
        """
        let b = try DeviceBackupFile.decode(Data(json.utf8))
        XCTAssertEqual(b.schema, 7)
        XCTAssertTrue(b.isFromNewerSchema)
        XCTAssertEqual(b.device.name, "Den")
        XCTAssertEqual(b.device.startupMode, 0)
        XCTAssertEqual(b.presets.count, 1)
        XCTAssertEqual(b.presets[0].slot, 2)
    }

    /// A Wi-Fi country in a file (hand-edited or from another client) is ignored:
    /// the country is fixed in the firmware, so a restore never writes it.
    func testWiFiCountryInABackupIsSkipped() throws {
        let json = """
        {
          "schema": 1,
          "device": {"name": "Den"},
          "presets": [],
          "wireless": {"bluetoothConfig": 7, "country": "GB", "wifiCountry": "GB"}
        }
        """
        let b = try DeviceBackupFile.decode(Data(json.utf8))
        XCTAssertEqual(b.wireless?.restoreSettings,
                       [.init(source: WirelessSources.bluetooth, settings: 7)])
        let again = try JSONSerialization.jsonObject(with: DeviceBackupFile.encode(b)) as! [String: Any]
        XCTAssertEqual(Set((again["wireless"] as! [String: Any]).keys), ["bluetoothConfig"])
        XCTAssertFalse(String(decoding: try DeviceBackupFile.encode(b), as: UTF8.self).lowercased().contains("country"))
    }

    func testMissingSectionsAndBadEntriesAreTolerated() throws {
        let json = """
        {
          "schema": 1,
          "device": {"name": 42, "startupMode": "x", "inputSourceNames": [{"source": 0, "name": "USB"}, {"bogus": 1}]},
          "presets": [
            {"slot": 0, "name": "Good", "document": {"channels": []}},
            {"name": "No slot", "document": {}},
            {"slot": 1, "name": "No document"},
            "not even an object"
          ],
          "controlSurfaces": {"bindings": ["zz", "00"], "capsVersion": "nine"}
        }
        """
        let b = try DeviceBackupFile.decode(Data(json.utf8))
        XCTAssertNil(b.device.name)
        XCTAssertNil(b.device.startupMode)
        XCTAssertEqual(b.device.inputSourceNames, [.init(source: 0, name: "USB")])
        XCTAssertEqual(b.presets.map(\.slot), [0])
        XCTAssertNil(b.controlInterfaces)
        XCTAssertNil(b.wireless)
        XCTAssertEqual(b.controlSurfaces?.capsVersion, 0)
        // Unparseable records read as cleared, not as a failure.
        XCTAssertEqual(b.controlSurfaces?.records(nouns: []).bindings.map(\.record.isConfigured), [false, false])
    }

    func testNonBackupJSONIsRejected() {
        XCTAssertThrowsError(try DeviceBackupFile.decode(Data("{}".utf8)))
        XCTAssertThrowsError(try DeviceBackupFile.decode(Data("[1,2]".utf8)))
        XCTAssertThrowsError(try DeviceBackupFile.decode(Data("not json".utf8)))
    }

    // MARK: Restore ordering

    func testActiveSlotIsRestoredLast() {
        let order = DeviceRestorePlanner.presetOrder(sampleBackup()).map(\.slot)
        XCTAssertEqual(order, [0, 3, 1])
    }

    func testInvalidAndDuplicateSlotsAreDropped() {
        var b = sampleBackup()
        let doc = b.presets[0].document
        b.presets += [.init(slot: 3, name: "Dup", document: doc),
                      .init(slot: 10, name: "Out", document: doc),
                      .init(slot: -1, name: "Neg", document: doc)]
        let order = DeviceRestorePlanner.presetOrder(b)
        XCTAssertEqual(order.map(\.slot), [0, 3, 1])
        XCTAssertEqual(order.first { $0.slot == 3 }?.name, "Music")
    }

    func testPinHoldersAreReleasedFirstAndPresetsPrecedeDeviceWideSettings() {
        let steps = DeviceRestorePlanner.steps(for: sampleBackup())
        XCTAssertEqual(steps.first, .releasePinHolders)
        let firstPreset = steps.firstIndex { if case .preset = $0 { return true } else { return false } }!
        let lastPreset = steps.lastIndex { if case .preset = $0 { return true } else { return false } }!
        XCTAssertEqual(steps[lastPreset], .preset(slot: 1))
        XCTAssertLessThan(steps.firstIndex(of: .deviceSettings)!, firstPreset)
        XCTAssertLessThan(steps.firstIndex(of: .wireless)!, firstPreset)
        XCTAssertLessThan(steps.firstIndex(of: .masterVolume)!, firstPreset)
        XCTAssertLessThan(steps.firstIndex(of: .wiring)!, firstPreset)
        XCTAssertGreaterThan(steps.firstIndex(of: .controlSurfaces)!, lastPreset)
        XCTAssertGreaterThan(steps.firstIndex(of: .controlInterfaces)!, lastPreset)
        XCTAssertGreaterThan(steps.firstIndex(of: .startup)!, lastPreset)
        XCTAssertEqual(steps.last, .outputLatency)
    }

    func testNothingToReleaseMeansNoReleaseStep() {
        var b = sampleBackup()
        b.controlSurfaces = nil
        b.controlInterfaces = nil
        let steps = DeviceRestorePlanner.steps(for: b)
        XCTAssertFalse(steps.contains(.releasePinHolders))
    }

    // MARK: Files from before the device saved its settings itself

    private func olderBackup(_ device: String) throws -> DeviceBackup {
        func preset(_ slot: Int, volume: Float, pin: Int) -> String {
            """
            {"slot": \(slot), "name": "P\(slot)", "document":
             {"schemaVersion": 1, "global": {"masterVolumeDb": \(volume), "lgSoundSyncEnabled": \(slot == 1)},
              "io": {"i2sBckPin": \(pin)}}}
            """
        }
        let json = """
        {"schema": 1, "device": \(device),
         "presets": [\(preset(0, volume: -10, pin: 11)), \(preset(1, volume: -25, pin: 12))]}
        """
        return try DeviceBackupFile.decode(Data(json.utf8))
    }

    func testOlderFileWithSettingsInPresetsUsesTheStartupPreset() throws {
        let startsWithDefault = try olderBackup(#"{"startupMode": 0, "defaultSlot": 1, "activeSlot": 0, "outputConfigMode": 1, "masterVolumeMode": 1}"#)
        XCTAssertEqual(startsWithDefault.masterVolumeDb, -25)
        XCTAssertEqual(startsWithDefault.startupVolume, StartupVolume(fixed: false, db: -25))
        XCTAssertEqual(startsWithDefault.wiring?.io.i2sBckPin, 12)
        XCTAssertEqual(startsWithDefault.lgSoundSyncEnabled, true)

        let startsWithLast = try olderBackup(#"{"startupMode": 1, "defaultSlot": 1, "activeSlot": 0}"#)
        XCTAssertEqual(startsWithLast.wiring?.io.i2sBckPin, 11)
        XCTAssertEqual(startsWithLast.lgSoundSyncEnabled, false)

        // The other preset's own values have no place any more, and the user is told.
        XCTAssertEqual(startsWithLast.settingsLost(of: startsWithLast.presets[0]), [])
        XCTAssertEqual(startsWithLast.settingsLost(of: startsWithLast.presets[1]),
                       ["LG Sound Sync", "master volume"])
        // Its pins go with it.
        XCTAssertEqual(startsWithLast.recall(of: startsWithLast.presets[0]), .usual)
        XCTAssertEqual(startsWithLast.recall(of: startsWithLast.presets[1]), [.input, .listeningVolume, .wiring])
    }

    func testOlderFileWithIndependentSettingsKeepsThem() throws {
        let b = try olderBackup("""
            {"startupMode": 0, "defaultSlot": 1, "activeSlot": 0, "outputConfigMode": 0, "masterVolumeMode": 0,
             "savedMasterVolumeDb": -40, "outputConfig": {"io": {"i2sBckPin": 20}}}
            """)
        XCTAssertEqual(b.masterVolumeDb, -40)
        XCTAssertEqual(b.settingsLost(of: b.presets[0]), ["LG Sound Sync"], "the presets' pins and volume were never used")
        XCTAssertEqual(b.recall(of: b.presets[0]), .usual)
        XCTAssertEqual(b.startupVolume, StartupVolume(fixed: true, db: -40), "that firmware always started at the stored level")
        XCTAssertEqual(b.wiring?.io.i2sBckPin, 20)
    }

    func testWhatAPresetRecallsSurvivesTheFile() throws {
        var b = sampleBackup()
        b.device.outputConfig = .init()
        b.presets[0].document.global.recall = Int(PresetRecall([.masterVolume, .wiring]).rawValue)
        b.presets[1].document.global.recall = 0xF1   // bits a newer app may add
        let back = try DeviceBackupFile.decode(DeviceBackupFile.encode(b))
        XCTAssertEqual(back.recall(of: back.presets[0]), [.masterVolume, .wiring])
        XCTAssertEqual(back.recall(of: back.presets[1]), .input)
        XCTAssertEqual(back.recall(of: back.presets[2]), .usual)
    }

    // MARK: Control-surface filtering

    func testEverythingFitsOnAnEqualDevice() {
        var block = newBlock()
        block.bindings = [binding(type: CS_TYPE_BUTTON), binding(type: CS_TYPE_LED, action: CS_ACT_IND_EQUALS)]
            .map { $0.toData().hexString }
        let plan = CsRestorePlan.make(block, for: caps())
        XCTAssertTrue(plan.skipped.isEmpty, "\(plan.skipped)")
        XCTAssertEqual(plan.bindings.count, 16)
        XCTAssertEqual(plan.bindings.filter(\.isConfigured).count, 2)
    }

    func testSmallerCapsDropWhatDoesNotFit() {
        var block = newBlock()
        var slots = Array(repeating: CsBinding(), count: 16)
        slots[0] = binding(type: CS_TYPE_BUTTON, noun: 50)       // noun past a 40-noun table
        slots[1] = binding(type: CS_TYPE_AUX_OUT, noun: 0, action: 0) // type past 8 types
        slots[2] = binding(type: CS_TYPE_BUTTON)                  // fits
        slots[12] = binding(type: CS_TYPE_BUTTON)                 // slot past 8 bindings
        block.bindings = slots.map { $0.toData().hexString }

        var ir = IrCommand()
        ir.proto = 1
        ir.noun = 1
        ir.action = UInt8(CS_ACT_TOGGLE)
        block.irCommands = Array(repeating: ir.toData().hexString, count: 16)

        let small = caps(typeCount: 8, maxBindings: 8, nounCount: 40, ir: 8, macros: 0)
        let plan = CsRestorePlan.make(block, for: small)

        XCTAssertEqual(plan.bindings.count, 8)
        XCTAssertFalse(plan.bindings[0].isConfigured)
        XCTAssertFalse(plan.bindings[1].isConfigured)
        XCTAssertTrue(plan.bindings[2].isConfigured)
        XCTAssertEqual(plan.irCommands.count, 8)
        XCTAssertTrue(plan.irCommands.allSatisfy(\.isConfigured))
        XCTAssertTrue(plan.skipped.contains { $0.contains("slot 1") && $0.contains("function") })
        XCTAssertTrue(plan.skipped.contains { $0.contains("slot 2") && $0.contains("component type") })
        XCTAssertTrue(plan.skipped.contains { $0.contains("slot 13") })
        XCTAssertTrue(plan.skipped.contains { $0.contains("IR remote command 9") })
    }

    // MARK: Backups from before caps 27

    /// One noun per target kind, at the same index as the device's own.
    private func targetedCaps(inputs: Int = 8, outputs: Int = 8) -> CsRestoreCaps {
        var c = caps(nounCount: 107, inputs: inputs, outputs: outputs)
        func set(_ noun: Int, _ kind: UInt8, _ count: Int) {
            c.nouns[noun].targetKind = kind
            c.nouns[noun].targetCount = UInt8(count)
        }
        set(CS_NOUN_PREAMP, CS_TARGET_INPUT_CH, inputs)
        set(CS_NOUN_OUTPUT_GAIN, CS_TARGET_OUTPUT_CH, outputs)
        set(CS_NOUN_OUTPUT_MUTE, CS_TARGET_OUTPUT_CH, outputs)
        set(CS_NOUN_LEVEL, CS_TARGET_DSP_CH, inputs + outputs)
        set(CS_NOUN_FILTER_FREQ, CS_TARGET_DSP_BAND, inputs + outputs)
        set(CS_NOUN_AUX, CS_TARGET_AUX, 16)
        return c
    }

    /// The 40-byte group: kind, three reserved, u32 mask, 32-byte name.
    private func oldGroup(_ kind: UInt8, _ mask: UInt32, _ name: String = "") -> String {
        var d = Data(count: 40)
        d[0] = kind
        for i in 0..<4 { d[4 + i] = UInt8((mask >> (8 * UInt32(i))) & 0xFF) }
        for (i, c) in name.utf8.enumerated() { d[8 + i] = c }
        return d.hexString
    }

    /// The old binding, byte for byte: event 6, target 7, index 8, bright 9,
    /// value 10, step 12, range 14 and 16, delays 18 and 20, extras 22.
    private func oldBinding(type: Int = CS_TYPE_BUTTON, noun: Int, flags: UInt8 = 0, target: UInt8,
                            index: UInt8 = 0) -> String {
        Data([UInt8(type), UInt8(noun), 1, flags, 5, 0xFF, 2, target, index, 0,
              0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B, 0x1C, 0, 0]).hexString
    }

    private func oldBlock(_ groups: [String] = []) -> DeviceBackup.ControlSurfacesBlock {
        var block = newBlock()
        block.capsVersion = 26
        block.groups = groups
        return block
    }

    func testOldBindingFieldsMoveToTheirNewPlaces() {
        var block = oldBlock()
        block.bindings = [oldBinding(noun: CS_NOUN_OUTPUT_GAIN, flags: CS_FLAG_WRAP, target: 3)]
        let plan = CsRestorePlan.make(block, for: targetedCaps())
        XCTAssertEqual(plan.skipped, [])
        XCTAssertEqual(plan.bindings[0], CsBinding(
            type: UInt8(CS_TYPE_BUTTON), noun: UInt8(CS_NOUN_OUTPUT_GAIN), action: 1, flags: CS_FLAG_WRAP,
            gpio0: 5, gpio1: 0xFF, targets: 1 << 3, event: 2,
            value: 0x1211, step: 0x1413, rangeMin: 0x1615, rangeMax: 0x1817, onDelay: 0x1A19, offDelay: 0x1C1B))
    }

    /// Every row of the migration table, through a binding.
    func testOldTargetsConvert() {
        let groups = [oldGroup(CS_TARGET_OUTPUT_CH, 0b1010, "Subs"), oldGroup(CS_TARGET_INPUT_CH, 0b11, "USB"),
                      oldGroup(CS_TARGET_DSP_CH, 0x0301, "Mixed"), oldGroup(CS_TARGET_OUTPUT_CH, 0), oldGroup(0, 0)]
        let g: UInt8 = 0x20
        let cases: [(String, Int, UInt8, UInt8, UInt8, UInt16?)] = [
            ("untargeted", CS_NOUN_MASTER_VOLUME, 0, 0, 0, 0),
            ("single input", CS_NOUN_PREAMP, 0, 7, 0, 1 << 7),
            ("single output", CS_NOUN_OUTPUT_GAIN, 0, 1, 0, 1 << 1),
            ("single DSP channel", CS_NOUN_LEVEL, 0, 15, 0, 1 << 15),
            ("single band", CS_NOUN_FILTER_FREQ, 0, 9, 20, 1 << 9),
            ("aux slot", CS_NOUN_AUX, 0, 4, 0, 1 << 4),
            ("output group", CS_NOUN_OUTPUT_GAIN, g, 0, 0, 0b1010),
            ("input group", CS_NOUN_PREAMP, g, 1, 0, 0b11),
            ("DSP group", CS_NOUN_LEVEL, g, 2, 0, 0x0301),
            ("DSP group on a band", CS_NOUN_FILTER_FREQ, g, 2, 3, 0x0301),
            ("crossover band keeps its outputs", CS_NOUN_FILTER_FREQ, g, 2, 20, 0x0300),
            ("wrong kind of group", CS_NOUN_OUTPUT_GAIN, g, 1, 0, nil),
            ("empty group", CS_NOUN_OUTPUT_GAIN, g, 3, 0, nil),
            ("unset group", CS_NOUN_OUTPUT_GAIN, g, 4, 0, nil),
            ("missing group", CS_NOUN_OUTPUT_GAIN, g, 7, 0, nil),
        ]
        for (label, noun, flags, target, index, expected) in cases {
            var block = oldBlock(groups)
            block.bindings = [oldBinding(noun: noun, flags: flags, target: target, index: index)]
            let plan = CsRestorePlan.make(block, for: targetedCaps())
            XCTAssertEqual(plan.bindings[0].isConfigured, expected != nil, label)
            XCTAssertEqual(plan.bindings[0].targets, expected ?? 0, label)
            XCTAssertEqual(plan.bindings[0].flags & g, 0, label)
            XCTAssertEqual(plan.skipped.isEmpty, expected != nil && label != "crossover band keeps its outputs",
                           "\(label): \(plan.skipped)")
        }
    }

    /// Containers have noun and target zero, which must not become channel 1.
    func testOldContainerBindingsKeepNoTargets() {
        for type in [CS_TYPE_IR, CS_TYPE_DISPLAY, CS_TYPE_AUX_OUT, CS_TYPE_AUX_PWM] {
            var c = targetedCaps()
            c.nouns[0].targetKind = CS_TARGET_OUTPUT_CH
            c.nouns[0].targetCount = 8
            var block = oldBlock()
            block.bindings = [Data([UInt8(type), 0, 0, 0, 6, 0xFF, 0, 0, 3, 80, 0, 50, 0, 0, 0, 0, 0, 0, 5, 0, 20, 0, 2, 0]).hexString]
            let b = CsRestorePlan.make(block, for: c).bindings[0]
            XCTAssertEqual(Int(b.type), type)
            XCTAssertEqual(b.targets, 0, "type \(type)")
            XCTAssertEqual(b.index, 3)
            XCTAssertEqual(b.baseBright, 80)
            XCTAssertEqual(b.value, 12800)
            XCTAssertEqual(b.onDelay, 5)
            XCTAssertEqual(b.offDelay, 20)
            XCTAssertEqual(b.extras, type == CS_TYPE_AUX_OUT || type == CS_TYPE_AUX_PWM ? 2 : 0)
        }
    }

    func testOldIrCommandsMacrosAndPagesConvert() {
        var block = oldBlock([oldGroup(CS_TARGET_OUTPUT_CH, 0b11, "Fronts"), oldGroup(CS_TARGET_OUTPUT_CH, 0b100)])
        let gain = UInt8(CS_NOUN_OUTPUT_GAIN), freq = UInt8(CS_NOUN_FILTER_FREQ)
        block.irCommands = [Data([gain, 2, 0x20 | CS_FLAG_REPEAT, 0, 0, 1, 7, 0, 0, 1, 0, 0, 0xD, 0xC, 0xB, 0xA]).hexString]
        var macro = Data("Night".utf8) + Data(count: 132 - 5)
        macro[32] = 2
        macro.replaceSubrange(36..<48, with: [gain, 5, 0x20, 0, 0, 0, 1, 0, 2, 0, 150, 0])
        macro.replaceSubrange(48..<60, with: [freq, 5, 0, 9, 21, 0, 80, 0, 0, 0, 0, 0])
        block.macros = [macro.hexString]
        block.displayPages = [Data([gain, 0, 0, 1 | 2 | 8]).hexString,          // named group
                              Data([gain, 1, 0, 1 | 2]).hexString,              // unnamed group
                              Data([freq, 9, 4, 1 | 4]).hexString,              // one channel, a band
                              Data([UInt8(CS_NOUN_MASTER_VOLUME), 0, 0, 1]).hexString]

        let plan = CsRestorePlan.make(block, for: targetedCaps())
        XCTAssertEqual(plan.skipped, [])
        XCTAssertEqual(plan.irCommands[0], IrCommand(noun: gain, action: 2, flags: CS_FLAG_REPEAT, targets: 0b11,
                                                     value: 7, step: 256, proto: 1, code: 0x0A0B_0C0D))
        XCTAssertEqual(plan.macros[0].name, "Night")
        XCTAssertEqual(plan.macros[0].steps[0], CsMacroStep(noun: gain, action: 5, targets: 0b11, value: 1, step: 2, preDelay: 150))
        XCTAssertEqual(plan.macros[0].steps[1], CsMacroStep(noun: freq, action: 5, index: 21, targets: 1 << 9, value: 80))
        XCTAssertEqual(plan.displayPages[0], CsDisplayPage(noun: gain, targets: 0b11, flags: 1 | 8, label: "Fronts Gain"))
        XCTAssertEqual(plan.displayPages[1], CsDisplayPage(noun: gain, targets: 0b100, flags: 1))
        XCTAssertEqual(plan.displayPages[2], CsDisplayPage(noun: freq, index: 4, targets: 1 << 9, flags: 1 | 4))
        XCTAssertEqual(plan.displayPages[3], CsDisplayPage(noun: UInt8(CS_NOUN_MASTER_VOLUME), flags: 1))
    }

    /// A long group name still leaves an 18-byte label.
    func testSeededLabelIsCut() {
        var block = oldBlock([oldGroup(CS_TARGET_OUTPUT_CH, 0b11, "Living Room Fronts")])
        block.displayPages = [Data([UInt8(CS_NOUN_OUTPUT_GAIN), 0, 0, 3]).hexString]
        XCTAssertEqual(CsRestorePlan.make(block, for: targetedCaps()).displayPages[0].label, "Living Room Fronts")
    }

    /// An RP2350 backup on an RP2040: missing channels go and are reported, and
    /// DSP channel numbers move because outputs start after two inputs, not eight.
    func testChannelsTheDeviceLacksAreDroppedAndReported() {
        var block = oldBlock([oldGroup(CS_TARGET_OUTPUT_CH, 0b1001_0010)])
        block.bindings = [oldBinding(noun: CS_NOUN_OUTPUT_GAIN, flags: 0x20, target: 0),
                          oldBinding(noun: CS_NOUN_PREAMP, target: 5),
                          oldBinding(noun: CS_NOUN_LEVEL, target: 9),
                          oldBinding(noun: CS_NOUN_LEVEL, target: 3)]
        let plan = CsRestorePlan.make(block, for: targetedCaps(inputs: 2, outputs: 4), savedInputCount: 8)
        XCTAssertEqual(plan.bindings[0].targets, 0b10)
        XCTAssertTrue(plan.skipped.contains { $0.contains("slot 1") && $0.contains("Out 5, Out 8") }, "\(plan.skipped)")
        XCTAssertFalse(plan.bindings[1].isConfigured)
        XCTAssertTrue(plan.skipped.contains { $0.contains("slot 2") && $0.contains("In 6") }, "\(plan.skipped)")
        XCTAssertEqual(plan.bindings[2].targets, 1 << 3, "Out 2 follows the two inputs")
        XCTAssertFalse(plan.bindings[3].isConfigured)
        XCTAssertEqual(DeviceBackup.inputCount(platform: "RP2350"), 8)
        XCTAssertEqual(DeviceBackup.inputCount(platform: "RP2040"), 2)
        XCTAssertNil(DeviceBackup.inputCount(platform: nil))
    }

    // MARK: Backups at caps 27

    func testNewRecordsRestoreLosslessly() {
        var block = newBlock()
        let gain = UInt8(CS_NOUN_OUTPUT_GAIN)
        let pot = CsBinding(type: UInt8(CS_TYPE_POT), noun: gain, action: UInt8(CS_ACT_ADJUST), flags: CS_FLAG_MATCH_ABS,
                            gpio0: 26, gpio1: 0xFF, targets: 0b1011, rangeMin: -5120, rangeMax: 0)
        let ir = IrCommand(noun: gain, action: UInt8(CS_ACT_INC), flags: CS_FLAG_REPEAT, targets: 0b110, step: 256,
                           proto: 1, code: 0xE718FF00)
        var macro = CsMacro(name: "Night", stepCount: 1)
        macro.steps[0] = CsMacroStep(noun: gain, action: UInt8(CS_ACT_SET), targets: 0xFF, value: -256, preDelay: 9)
        let page = CsDisplayPage(noun: gain, targets: 0b11, flags: CS_DPAGE_ACTIVE | CS_DPAGE_BAR, label: "Fronts")
        block.bindings = [pot.toData().hexString]
        block.irCommands = [ir.toData().hexString]
        block.macros = [macro.fullData().hexString]
        block.displayPages = [page.toData().hexString]
        let plan = CsRestorePlan.make(block, for: targetedCaps())
        XCTAssertEqual(plan.skipped, [])
        XCTAssertEqual(plan.bindings[0], pot)
        XCTAssertEqual(plan.irCommands[0], ir)
        XCTAssertEqual(plan.macros[0], macro)
        XCTAssertEqual(plan.displayPages[0], page)
    }

    /// A flag that needs two channels goes when only one of them exists here.
    func testMultiChannelFlagsClearedWithOneChannelLeft() {
        var block = newBlock()
        block.bindings = [CsBinding(type: UInt8(CS_TYPE_POT), noun: UInt8(CS_NOUN_OUTPUT_GAIN), flags: CS_FLAG_MATCH_ABS,
                                    targets: 0b1000_0001).toData().hexString]
        let plan = CsRestorePlan.make(block, for: targetedCaps(inputs: 2, outputs: 4))
        XCTAssertEqual(plan.bindings[0].targets, 1)
        XCTAssertEqual(plan.bindings[0].flags, 0)
    }

    func testRecordWithNoChannelsIsSkippedWithAReason() {
        var block = newBlock()
        block.bindings = [binding(type: CS_TYPE_BUTTON, noun: UInt8(CS_NOUN_OUTPUT_GAIN)).toData().hexString]
        let plan = CsRestorePlan.make(block, for: targetedCaps())
        XCTAssertFalse(plan.bindings[0].isConfigured)
        XCTAssertTrue(plan.skipped.contains { $0.contains("no channels selected") }, "\(plan.skipped)")
    }

    /// Caps 27 with a group list is the discarded format: old record layouts
    /// under the new version number.  It must be refused, never read.
    func testDiscardedGroupFormatIsRefused() {
        var block = newBlock()
        block.groups = Array(repeating: Data(count: 36).hexString, count: 8)
        block.bindings = [oldBinding(noun: CS_NOUN_OUTPUT_GAIN, target: 3)]
        XCTAssertFalse(block.isReadable)
        XCTAssertTrue(block.records(nouns: targetedCaps().nouns).bindings.isEmpty)
        let plan = CsRestorePlan.make(block, for: targetedCaps())
        XCTAssertTrue(plan.bindings.isEmpty)
        XCTAssertFalse(plan.skipped.isEmpty)
    }

    func testOlderFirmwareGetsNoRecords() {
        var block = newBlock()
        block.bindings = [binding(type: CS_TYPE_BUTTON).toData().hexString]
        let plan = CsRestorePlan.make(block, for: caps(version: 26))
        XCTAssertTrue(plan.bindings.isEmpty)
        XCTAssertFalse(plan.skipped.isEmpty)
    }

    func testMacrosAreTruncatedToTheDeviceStepLimit() {
        var m = CsMacro()
        m.name = "Long"
        m.stepCount = 8
        for i in 0..<8 { m.steps[i].noun = 1; m.steps[i].action = UInt8(CS_ACT_TOGGLE); m.steps[i].value = Int16(i) }
        var block = newBlock()
        block.macros = [m.fullData().hexString, m.fullData().hexString]
        let plan = CsRestorePlan.make(block, for: caps(macros: 1, steps: 4))
        XCTAssertEqual(plan.macros.count, 1)
        XCTAssertEqual(plan.macros[0].stepCount, 4)
        XCTAssertFalse(plan.macros[0].steps[4].isConfigured)
        XCTAssertTrue(plan.skipped.contains { $0.contains("Automation 2") })
    }

    // MARK: Automation triggers

    /// Mute as a bool, output level as a 16-channel level, S/PDIF format as a four-way choice.
    private func automationCaps(version: UInt8 = CS_AUTOMATION_CAPS, inputs: Int = 8, outputs: Int = 8,
                                macros: UInt8 = 8) -> CsRestoreCaps {
        var c = caps(version: version, nounCount: 111, macros: macros, inputs: inputs, outputs: outputs)
        for n in c.nouns.indices { c.nouns[n].kind = CS_KIND_BOOL }
        c.nouns[CS_NOUN_LEVEL].kind = CS_KIND_CONTINUOUS
        c.nouns[CS_NOUN_LEVEL].minQ8 = -60 * 256
        c.nouns[CS_NOUN_LEVEL].targetKind = CS_TARGET_DSP_CH
        c.nouns[CS_NOUN_LEVEL].targetCount = UInt8(inputs + outputs)
        c.nouns[CS_NOUN_SPDIF_FORMAT].kind = CS_KIND_ENUM
        c.nouns[CS_NOUN_SPDIF_FORMAT].enumCount = 4
        return c
    }

    private func automationTrigger(level targets: UInt16 = 0x0300, format: Int16 = 2) -> CsAutoTrigger {
        var t = CsAutoTrigger()
        t.add(.events, CsAutoTerm(noun: UInt8(CS_NOUN_SPDIF_FORMAT), op: CS_AUTO_OP_EQ, value: format))
        t.add(.conditions, CsAutoTerm(noun: UInt8(CS_NOUN_LEVEL), op: CS_AUTO_OP_LT, flags: CS_FLAG_REQUIRE_ALL,
                                      targets: targets, value: -40 * 256))
        return t
    }

    func testTriggersRoundTripAndRestoreLosslessly() throws {
        var block = newBlock()
        block.capsVersion = Int(CS_AUTOMATION_CAPS)
        block.automations = [CsAutoTrigger().toData().hexString, automationTrigger().toData().hexString]
        block.automationsArmed = false
        var b = sampleBackup()
        b.controlSurfaces = block
        let back = try XCTUnwrap(DeviceBackupFile.decode(DeviceBackupFile.encode(b)).controlSurfaces)
        XCTAssertEqual(back.automationsArmed, false)
        let plan = CsRestorePlan.make(back, for: automationCaps())
        XCTAssertEqual(plan.skipped, [])
        XCTAssertEqual(plan.triggers.count, 8)
        XCTAssertEqual(plan.triggers[1], automationTrigger())
        XCTAssertFalse(plan.triggers[0].isConfigured)
        XCTAssertEqual(plan.configuredCount, 1)
    }

    /// Output channels move with the input count, and "every channel" goes with the second one.
    func testTriggerChannelsFollowTheDevice() {
        var block = newBlock()
        block.automations = [automationTrigger(level: 0x8100).toData().hexString]
        let plan = CsRestorePlan.make(block, for: automationCaps(inputs: 2, outputs: 4), savedInputCount: 8)
        XCTAssertEqual(plan.triggers[0].conditions[0].targets, 1 << 2)
        XCTAssertEqual(plan.triggers[0].conditions[0].flags, 0)
        XCTAssertTrue(plan.skipped.contains { $0.contains("Out 8") }, "\(plan.skipped)")
    }

    func testTriggerThatDoesNotFitIsLeftOutWhole() {
        for bad in [automationTrigger(level: 0), automationTrigger(format: 4)] {
            var block = newBlock()
            block.automations = [bad.toData().hexString]
            let plan = CsRestorePlan.make(block, for: automationCaps())
            XCTAssertFalse(plan.triggers[0].isConfigured)
            XCTAssertEqual(plan.skipped.count, 1, "\(plan.skipped)")
        }
        var noFormat = automationCaps()
        noFormat.nouns[CS_NOUN_SPDIF_FORMAT].actions = 0
        var block = newBlock()
        block.automations = [automationTrigger().toData().hexString]
        XCTAssertFalse(CsRestorePlan.make(block, for: noFormat).triggers[0].isConfigured)
    }

    func testTriggersAndOlderFirmwareOrFiles() {
        var block = newBlock()
        block.automations = [automationTrigger().toData().hexString]
        let old = CsRestorePlan.make(block, for: automationCaps(version: CS_CHANNEL_MASK_CAPS))
        XCTAssertTrue(old.triggers.isEmpty)
        XCTAssertEqual(old.skipped.count, 1)
        // A file from before automations clears what the device has.
        let cleared = CsRestorePlan.make(newBlock(), for: automationCaps())
        XCTAssertEqual(cleared.triggers, Array(repeating: CsAutoTrigger(), count: 8))
        XCTAssertEqual(cleared.skipped, [])
    }

    /// Kept in a backup, restored where the firmware has it, named where it does not.
    func testDisplayPowerRestoresOnlyWhereSupported() throws {
        let power = CsDisplayPower(dimAfter: 3, offAfter: 10, flags: CS_DPWR_DIM_PLAYING)
        var block = newBlock()
        block.displayPower = power.toData().hexString
        var b = sampleBackup()
        b.controlSurfaces = block
        let back = try XCTUnwrap(DeviceBackupFile.decode(DeviceBackupFile.encode(b)).controlSurfaces)
        XCTAssertEqual(back.decodedDisplayPower, power)

        var device = caps()
        device.capsVersion = Int(CS_DISPLAY_POWER_CAPS)
        XCTAssertEqual(CsRestorePlan.make(back, for: device).displayPower, power)
        XCTAssertNil(CsRestorePlan.make(newBlock(), for: device).displayPower, "an older backup leaves it alone")

        device.capsVersion = Int(CS_DISPLAY_POWER_CAPS) - 1
        let older = CsRestorePlan.make(back, for: device)
        XCTAssertNil(older.displayPower)
        XCTAssertTrue(older.skipped.contains { $0.contains("dimming") })
        block.displayPower = CsDisplayPower().toData().hexString
        XCTAssertEqual(CsRestorePlan.make(block, for: device).skipped, [], "always bright is what it does anyway")
    }

    func testNoDisplaySupportSkipsTheDisplay() {
        var page = CsDisplayPage()
        page.flags = CS_DPAGE_ACTIVE
        var block = newBlock()
        block.bindings = [binding(type: CS_TYPE_DISPLAY, noun: 0, action: 0).toData().hexString]
        block.displayPages = [page.toData().hexString]
        let plan = CsRestorePlan.make(block, for: caps(typeCount: 8))
        XCTAssertFalse(plan.bindings[0].isConfigured)
        XCTAssertNil(plan.displayConfig)
        XCTAssertTrue(plan.displayPages.isEmpty)
        XCTAssertTrue(plan.skipped.contains { $0.contains("display") })
    }

    // MARK: Restore mode

    func testRestoreFillDisablesAbsentFeatureBlocks() {
        var caps = PresetRestoreCapabilities()
        caps.platform = "RP2350"
        caps.inputs = 2
        caps.outputs = 4
        caps.psybass = true
        caps.subharm = true
        caps.tube = true
        caps.spatial = true
        caps.upmix = true
        caps.crossover = true
        caps.limiter = true
        caps.decode = true

        var doc = PresetDocument()
        var ch = PresetDocument.ChannelBlock()
        ch.channelId = PresetChannelID.id(forInput: 0)
        ch.inputIndex = 0
        doc.channels = [ch]

        let filled = doc.filledForRestore(caps)
        XCTAssertNotNil(filled.psybass)
        XCTAssertNotNil(filled.subharm)
        XCTAssertNotNil(filled.tube)
        XCTAssertNotNil(filled.spatial)
        XCTAssertNotNil(filled.upmix)
        XCTAssertNotNil(filled.decode)
        XCTAssertEqual(filled.psybass?.enabled, false)
        // An empty EQ becomes a flat band, which flattens the whole bank.
        XCTAssertEqual(filled.channels[0].eq.map(\.type), [FilterType.flat.rawValue])
        // Absent channels are added flat: one more input, four outputs.
        XCTAssertEqual(filled.channels.count, 6)
        let outputs = filled.channels.filter(\.isOutput)
        XCTAssertEqual(outputs.count, 4)
        XCTAssertTrue(outputs.allSatisfy { !$0.crossover.isEmpty && $0.limiter != nil })
        // Every crosspoint is named, so none keeps a previous slot's routing.
        XCTAssertEqual(filled.matrix.count, MAX_MATRIX_INPUTS * 4)
        XCTAssertTrue(filled.matrix.allSatisfy { !$0.enabled })
    }

    func testRestoreFillLeavesUnsupportedFeaturesAlone() {
        var doc = PresetDocument()
        var cp = PresetDocument.CrosspointBlock()
        cp.input = 0
        cp.output = 0
        cp.enabled = true
        doc.matrix = [cp]
        var caps = PresetRestoreCapabilities()
        caps.inputs = 0
        caps.outputs = 1
        let filled = doc.filledForRestore(caps)
        XCTAssertNil(filled.psybass)
        XCTAssertNil(filled.tube)
        XCTAssertNil(filled.decode)
        XCTAssertTrue(filled.matrix.first { $0.input == 0 && $0.output == 0 }!.enabled)
    }

    func testImportOptionsDefaultToNonRestore() {
        XCTAssertFalse(PresetApplyOptions().restoreMode)
    }
}
