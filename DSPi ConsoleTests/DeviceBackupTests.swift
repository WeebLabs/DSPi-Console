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
        b.device.outputConfigMode = OUTPUT_CONFIG_MODE_WITH_PRESET
        b.device.masterVolumeMode = MASTER_VOLUME_MODE_INDEPENDENT
        b.device.savedMasterVolumeDb = -12.5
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
        cs.capsVersion = 24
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

    private func caps(version: UInt8 = 24, typeCount: Int = 11, maxBindings: UInt8 = 16,
                      nounCount: Int = 60, ir: UInt8 = 16, groups: UInt8 = 8, macros: UInt8 = 8,
                      steps: UInt8 = 8, pages: UInt8 = 16,
                      inputs: Int = 8, outputs: Int = 8) -> CsRestoreCaps {
        var h = CsCapsHeader()
        h.capsVersion = version
        h.maxBindings = maxBindings
        h.typeCount = UInt8(typeCount)
        h.nounCount = UInt8(nounCount)
        h.types = (0..<typeCount).map { _ in CsTypeDesc(actions: 0x0FFF, pinCount: 1, pinClass: 0) }
        h.maxIrCommands = ir
        h.maxGroups = groups
        h.maxMacros = macros
        h.maxMacroSteps = steps
        var noun = CsNounDesc()
        noun.kind = 0
        noun.actions = 0x0FFF
        noun.dflags = CS_NDF_DISPLAY
        return CsRestoreCaps(caps: h, nouns: Array(repeating: noun, count: nounCount), displayMaxPages: pages,
                             inputCount: inputs, outputCount: outputs)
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
        XCTAssertEqual(back.device.savedMasterVolumeDb, -12.5)
        XCTAssertEqual(back.presets.map(\.slot), [3, 1, 0])
        XCTAssertEqual(back.presets[0].name, "Music")
        XCTAssertEqual(back.presets[0].document.channels.first?.eq.first?.freqHz, 1000)
        XCTAssertEqual(back.controlSurfaces?.decodedBindings.first?.gpio0, 3)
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
        XCTAssertEqual(b.controlSurfaces?.decodedBindings.map(\.isConfigured), [false, false])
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
        XCTAssertLessThan(steps.firstIndex(of: .independentMasterVolume)!, firstPreset)
        XCTAssertGreaterThan(steps.firstIndex(of: .controlSurfaces)!, lastPreset)
        XCTAssertGreaterThan(steps.firstIndex(of: .controlInterfaces)!, lastPreset)
        XCTAssertGreaterThan(steps.firstIndex(of: .startup)!, lastPreset)
        XCTAssertEqual(steps.last, .outputLatency)
    }

    func testNothingToReleaseMeansNoReleaseStep() {
        var b = sampleBackup()
        b.controlSurfaces = nil
        b.controlInterfaces = nil
        b.device.masterVolumeMode = MASTER_VOLUME_MODE_WITH_PRESET
        let steps = DeviceRestorePlanner.steps(for: b)
        XCTAssertFalse(steps.contains(.releasePinHolders))
        XCTAssertFalse(steps.contains(.independentMasterVolume))
        XCTAssertFalse(steps.contains(.independentOutputConfig))
    }

    // MARK: Control-surface filtering

    func testEverythingFitsOnAnEqualDevice() {
        var block = DeviceBackup.ControlSurfacesBlock()
        block.bindings = [binding(type: CS_TYPE_BUTTON), binding(type: CS_TYPE_LED, action: CS_ACT_IND_EQUALS)]
            .map { $0.toData().hexString }
        let plan = CsRestorePlan.make(block, for: caps())
        XCTAssertTrue(plan.skipped.isEmpty, "\(plan.skipped)")
        XCTAssertEqual(plan.bindings.count, 16)
        XCTAssertEqual(plan.bindings.filter(\.isConfigured).count, 2)
    }

    func testSmallerCapsDropWhatDoesNotFit() {
        var block = DeviceBackup.ControlSurfacesBlock()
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

        var group = CsGroup()
        group.memberMask = 0b11
        block.groups = Array(repeating: group.toData().hexString, count: 8)

        let small = caps(version: 6, typeCount: 8, maxBindings: 8, nounCount: 40, ir: 8, groups: 0, macros: 0)
        let plan = CsRestorePlan.make(block, for: small)

        XCTAssertEqual(plan.bindings.count, 8)
        XCTAssertFalse(plan.bindings[0].isConfigured)
        XCTAssertFalse(plan.bindings[1].isConfigured)
        XCTAssertTrue(plan.bindings[2].isConfigured)
        XCTAssertEqual(plan.irCommands.count, 8)
        XCTAssertTrue(plan.irCommands.allSatisfy(\.isConfigured))
        XCTAssertTrue(plan.groups.isEmpty)
        XCTAssertTrue(plan.skipped.contains { $0.contains("slot 1") && $0.contains("function") })
        XCTAssertTrue(plan.skipped.contains { $0.contains("slot 2") && $0.contains("component type") })
        XCTAssertTrue(plan.skipped.contains { $0.contains("slot 13") })
        XCTAssertTrue(plan.skipped.contains { $0.contains("IR remote command 9") })
        XCTAssertTrue(plan.skipped.contains { $0.contains("target groups") })
    }

    /// A pre-v27 backup holds typed 40-byte groups: inputs and all-channel
    /// masks carry over, outputs move past the device's inputs.
    func testLegacyGroupsConvertOnRestore() {
        func legacy(_ kind: UInt8, _ mask: UInt32, _ name: String) -> String {
            var d = Data(count: 40)
            d[0] = kind
            for i in 0..<4 { d[4 + i] = UInt8((mask >> (8 * UInt32(i))) & 0xFF) }
            for (i, c) in name.utf8.enumerated() { d[8 + i] = c }
            return d.hexString
        }
        var block = DeviceBackup.ControlSurfacesBlock()
        block.capsVersion = 26
        block.groups = [legacy(CS_TARGET_OUTPUT_CH, 0b11, "Fronts"),
                        legacy(CS_TARGET_INPUT_CH, 0b11, "USB"),
                        legacy(CS_TARGET_DSP_CH, 0x0101, "Mixed"),
                        legacy(0, 0b11, "Stale")]

        let rp2040 = CsRestorePlan.make(block, for: caps(version: 27, inputs: 2, outputs: 4))
        XCTAssertEqual(rp2040.groups[0], CsGroup(memberMask: 0b1100, name: "Fronts"))
        XCTAssertEqual(rp2040.groups[1], CsGroup(memberMask: 0b11, name: "USB"))
        XCTAssertEqual(rp2040.groups[2].memberMask, 0x01)   // bit 8 is past the 6 channels
        XCTAssertTrue(rp2040.skipped.contains { $0.contains("Target group 3") && $0.contains("dropped") })
        XCTAssertFalse(rp2040.groups[3].isConfigured)

        let rp2350 = CsRestorePlan.make(block, for: caps(version: 27, inputs: 8, outputs: 8))
        XCTAssertEqual(rp2350.groups[0].memberMask, 0x0300)
        XCTAssertEqual(rp2350.groups[2], CsGroup(memberMask: 0x0101, name: "Mixed"))
    }

    /// A current backup stores the 36-byte record, restored as-is.
    func testUntypedGroupsRestoreAsStored() {
        var block = DeviceBackup.ControlSurfacesBlock()
        block.capsVersion = 27
        block.groups = [CsGroup(memberMask: 0x0301, name: "Zone").toData().hexString]
        let plan = CsRestorePlan.make(block, for: caps(version: 27))
        XCTAssertEqual(plan.groups.first, CsGroup(memberMask: 0x0301, name: "Zone"))
        XCTAssertTrue(plan.skipped.isEmpty)
    }

    /// Before caps v27 the device wants the typed record, which this build no
    /// longer writes, so groups are skipped rather than sent in the wrong form.
    func testGroupsSkippedOnPreV27Firmware() {
        var block = DeviceBackup.ControlSurfacesBlock()
        block.groups = [CsGroup(memberMask: 0b11, name: "Pair").toData().hexString]
        let plan = CsRestorePlan.make(block, for: caps(version: 26))
        XCTAssertTrue(plan.groups.isEmpty)
        XCTAssertTrue(plan.skipped.contains { $0.contains("target groups") })
    }

    func testFieldsNewerThanTheCapsAreClearedNotRejected() {
        var b = binding(type: CS_TYPE_LED, action: CS_ACT_IND_EQUALS)
        b.onDelay = 20
        b.offDelay = 5
        var pwm = binding(type: CS_TYPE_LED_PWM, action: CS_ACT_IND_LEVEL)
        pwm.baseBright = 128
        var block = DeviceBackup.ControlSurfacesBlock()
        block.bindings = [b, pwm].map { $0.toData().hexString }
        var cfg = CsDisplayCfg()
        cfg.flags = CS_DCFG_LABEL_ALIGN
        cfg.scrollStep = 3
        block.displayConfig = cfg.toData().hexString
        var page = CsDisplayPage()
        page.noun = 1
        page.flags = CS_DPAGE_ACTIVE | CS_DPAGE_BAR
        block.displayPages = [page.toData().hexString]

        let plan = CsRestorePlan.make(block, for: caps(version: 7, typeCount: 9))
        XCTAssertTrue(plan.bindings[0].isConfigured)
        XCTAssertEqual(plan.bindings[0].onDelay, 0)
        XCTAssertEqual(plan.bindings[0].offDelay, 0)
        XCTAssertEqual(plan.bindings[1].baseBright, 0)
        XCTAssertEqual((plan.displayConfig?.flags ?? 0) & CS_DCFG_LABEL_ALIGN, 0)
        XCTAssertEqual(plan.displayConfig?.scrollStep, 0)
        XCTAssertTrue(plan.displayPages[0].isActive)
        XCTAssertFalse(plan.displayPages[0].hasBar)
        XCTAssertFalse(plan.skipped.isEmpty)
    }

    func testMacrosAreTruncatedToTheDeviceStepLimit() {
        var m = CsMacro()
        m.name = "Long"
        m.stepCount = 8
        for i in 0..<8 { m.steps[i].noun = 1; m.steps[i].action = UInt8(CS_ACT_TOGGLE); m.steps[i].value = Int16(i) }
        var block = DeviceBackup.ControlSurfacesBlock()
        block.macros = [m.fullData().hexString, m.fullData().hexString]
        let plan = CsRestorePlan.make(block, for: caps(macros: 1, steps: 4))
        XCTAssertEqual(plan.macros.count, 1)
        XCTAssertEqual(plan.macros[0].stepCount, 4)
        XCTAssertFalse(plan.macros[0].steps[4].isConfigured)
        XCTAssertTrue(plan.skipped.contains { $0.contains("Macro 2") })
    }

    func testNoDisplaySupportSkipsTheDisplay() {
        var page = CsDisplayPage()
        page.flags = CS_DPAGE_ACTIVE
        var block = DeviceBackup.ControlSurfacesBlock()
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
