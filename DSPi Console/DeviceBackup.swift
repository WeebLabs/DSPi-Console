import Foundation

/// Everything a device stores, in one `.dspibackup` file: every occupied preset
/// slot as a full `PresetDocument`, plus the device-wide settings that no preset
/// carries (names, wiring, control surfaces, control interfaces, wireless sources).
///
/// The file is meant to survive a firmware downgrade, so the schema is
/// additive-only and the reader is deliberately forgiving: unknown keys are
/// ignored, missing keys take defaults, a bad entry drops only itself, and a
/// newer `schema` is read as far as this build understands it rather than
/// refused.  Whether a value still applies is decided at restore time against
/// what the connected device reports (see `DeviceRestorePlanner`).
///
/// Control-surface and control-interface records are kept as the firmware's
/// own wire bytes (hex), so nothing a newer firmware stored is lost in a
/// round trip through a build that does not model every field.
struct DeviceBackup: Codable {

    static let currentSchema = 2
    static let fileExtension = "dspibackup"

    var schema: Int = currentSchema
    var meta = Meta()
    var device = DeviceBlock()
    var presets: [PresetEntry] = []
    var controlSurfaces: ControlSurfacesBlock?
    var controlInterfaces: ControlInterfacesBlock?
    var wireless: WirelessBlock?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = c.lenient(.schema, 0)
        meta = c.lenient(.meta, Meta())
        device = c.lenient(.device, DeviceBlock())
        presets = c.lenient(.presets, LossyArray<PresetEntry>()).elements
        controlSurfaces = c.lenient(.controlSurfaces, nil)
        controlInterfaces = c.lenient(.controlInterfaces, nil)
        wireless = c.lenient(.wireless, nil)
    }

    /// True when the file was written by a newer build.  Still readable: the
    /// restore applies what this build understands and says so.
    var isFromNewerSchema: Bool { schema > Self.currentSchema }

    // MARK: Meta

    struct Meta: Codable {
        /// ISO-8601 UTC, kept as a string for the same reason as PresetDocument's.
        var savedUtc: String = ""
        var appVersion: String?
        var platform: String?
        var firmwareVersion: String?
        var wireFormatVersion: Int = 0
        var serial: String?
        var deviceName: String?

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            savedUtc = c.lenient(.savedUtc, "")
            appVersion = c.lenient(.appVersion, nil)
            platform = c.lenient(.platform, nil)
            firmwareVersion = c.lenient(.firmwareVersion, nil)
            wireFormatVersion = c.lenient(.wireFormatVersion, 0)
            serial = c.lenient(.serial, nil)
            deviceName = c.lenient(.deviceName, nil)
        }
    }

    // MARK: Device-wide settings

    /// Settings the device keeps apart from the preset slots.  Every
    /// field is optional: nil means the source device did not have it, and the
    /// restore leaves the target's value alone.
    struct DeviceBlock: Codable {
        var name: String?
        var inputSourceNames: [SourceName]?
        var startupMode: Int?
        var defaultSlot: Int?
        var activeSlot: Int?
        /// The master volume at the time of the backup.
        var masterVolumeDb: Float?
        var startupVolume: StartupVolume?
        var savePolicy: SavePolicy?
        var lgSoundSyncEnabled: Bool?
        /// Read from older files only, whose firmware could store a master volume
        /// apart from the presets; the device then always started with it.
        private(set) var savedMasterVolumeDb: Float?
        var outputLatencyId: Int?
        /// Board-level in the firmware's directory, so it lives here and not
        /// in the presets.
        var dacHwMute: PresetDocument.DacHwMuteBlock?
        /// Pins, clocks, limiters and decoding.  Nil in older files whose presets
        /// carried them; see `DeviceBackup.wiring`.
        var outputConfig: OutputConfigBlock?

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.lenient(.name, nil)
            inputSourceNames = c.lenient(.inputSourceNames, nil as LossyArray<SourceName>?)?.elements
            startupMode = c.lenient(.startupMode, nil)
            defaultSlot = c.lenient(.defaultSlot, nil)
            activeSlot = c.lenient(.activeSlot, nil)
            masterVolumeDb = c.lenient(.masterVolumeDb, nil)
            startupVolume = c.lenient(.startupVolume, nil)
            savePolicy = c.lenient(.savePolicy, nil)
            lgSoundSyncEnabled = c.lenient(.lgSoundSyncEnabled, nil)
            savedMasterVolumeDb = c.lenient(.savedMasterVolumeDb, nil)
            outputLatencyId = c.lenient(.outputLatencyId, nil)
            dacHwMute = c.lenient(.dacHwMute, nil)
            outputConfig = c.lenient(.outputConfig, nil)
        }
    }

    struct SourceName: Codable, Equatable {
        var source: Int
        var name: String
    }

    /// The device's inputs and outputs: pins and clocks, the output limiters (by
    /// output index) and the AC-3 / DTS decode settings.
    struct OutputConfigBlock: Codable {
        var io = PresetDocument.IoBlock()
        var limiters: [PresetDocument.LimiterBlock]?
        var decode: PresetDocument.DecodeBlock?

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            io = c.lenient(.io, PresetDocument.IoBlock())
            limiters = c.lenient(.limiters, nil)
            decode = c.lenient(.decode, nil)
        }

        /// A document carrying only this block, for the hardware-IO apply.
        /// Limiters ride on output channel blocks, which is where the apply
        /// looks for them.
        func asDocument() -> PresetDocument {
            var doc = PresetDocument()
            doc.io = io
            doc.decode = decode
            for (output, limiter) in (limiters ?? []).enumerated() {
                var ch = PresetDocument.ChannelBlock()
                ch.isOutput = true
                ch.outputIndex = output
                ch.limiter = limiter
                doc.channels.append(ch)
            }
            return doc
        }
    }

    // MARK: Older files

    /// The preset a device from before self-saving settings started with.  What
    /// is now one setting per device comes from it when an older file kept it
    /// in the presets, as the firmware does when it takes over its own.
    private var startupPreset: PresetDocument? { startupEntry?.document }

    private var startupEntry: PresetEntry? {
        let slot = device.startupMode == 1 ? device.activeSlot : device.defaultSlot
        return presets.first { $0.slot == slot } ?? presets.first { $0.slot == device.activeSlot } ?? presets.first
    }

    /// What a preset of an older file kept for itself and a restore cannot give
    /// it, because the device now has one value taken from the startup preset.
    func settingsLost(of entry: PresetEntry) -> [String] {
        guard let kept = startupEntry, kept.slot != entry.slot else { return [] }
        let a = kept.document, b = entry.document
        var lost: [String] = []
        if device.outputConfig == nil {
            let limiters = { (d: PresetDocument) in
                Dictionary(d.channels.filter(\.isOutput).map { ($0.outputIndex ?? -1, $0.limiter) }) { _, last in last }
            }
            if limiters(a) != limiters(b) { lost.append("output limiters") }
            if a.decode != b.decode { lost.append("AC-3 and DTS decoding") }
        }
        if device.lgSoundSyncEnabled == nil, a.global.lgSoundSyncEnabled != b.global.lgSoundSyncEnabled {
            lost.append("LG Sound Sync")
        }
        if device.masterVolumeDb == nil, device.savedMasterVolumeDb == nil, a.global.masterVolumeDb != b.global.masterVolumeDb {
            lost.append("master volume")
        }
        return lost
    }

    /// What a preset recalls.  In an older file whose presets kept the wiring,
    /// one with other pins than the startup preset gets wiring of its own.
    func recall(of entry: PresetEntry) -> PresetRecall {
        if let bits = entry.document.global.recall {
            return PresetRecall(rawValue: UInt8(truncatingIfNeeded: bits)).intersection(.all)
        }
        guard device.outputConfig == nil, let kept = startupEntry?.document.io.sharedWiring,
              kept != entry.document.io.sharedWiring else { return .usual }
        return PresetRecall.usual.union(.wiring)
    }

    /// Pins, clocks, limiters and decoding to restore.
    var wiring: PresetDocument? { device.outputConfig?.asDocument() ?? startupPreset }

    var lgSoundSyncEnabled: Bool? { device.lgSoundSyncEnabled ?? startupPreset?.global.lgSoundSyncEnabled }

    var masterVolumeDb: Float? {
        device.masterVolumeDb ?? device.savedMasterVolumeDb ?? startupPreset?.global.masterVolumeDb
    }

    var startupVolume: StartupVolume? {
        if let stored = device.startupVolume { return stored }
        if let db = device.savedMasterVolumeDb { return StartupVolume(fixed: true, db: db) }
        return startupPreset == nil ? nil : StartupVolume(fixed: false, db: masterVolumeDb ?? 0)
    }

    // MARK: Presets

    struct PresetEntry: Codable {
        var slot: Int
        var name: String = ""
        var document: PresetDocument

        init(slot: Int, name: String, document: PresetDocument) {
            self.slot = slot
            self.name = name
            self.document = document
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            // A preset without a slot or a document is useless; let it drop.
            slot = try c.decode(Int.self, forKey: .slot)
            name = c.lenient(.name, "")
            // Decoded directly, not through PresetDocumentFile: a document
            // from a newer build is read as far as this one understands it.
            document = try c.decode(PresetDocument.self, forKey: .document)
        }
    }

    // MARK: Control surfaces

    /// Wire records as hex, indexed by slot.  `capsVersion` decides their layout,
    /// so read them only through `records(nouns:)`.
    struct ControlSurfacesBlock: Codable {
        var capsVersion: Int = 0
        var bindings: [String] = []
        var names: [String] = []
        var irCommands: [String] = []
        /// Only in files from before CS_CHANNEL_MASK_CAPS, whose records point at
        /// these.  Kept as read, and never written into a new backup.
        var groups: [String]?
        var macros: [String] = []
        /// What starts each macro, by the same index.  Absent before CS_AUTOMATION_CAPS.
        var automations: [String] = []
        var automationsArmed: Bool?
        var displayConfig: String?
        /// Absent before CS_DISPLAY_POWER_CAPS.
        var displayPower: String?
        var displayPages: [String] = []

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            capsVersion = c.lenient(.capsVersion, 0)
            bindings = c.lenient(.bindings, [])
            names = c.lenient(.names, [])
            irCommands = c.lenient(.irCommands, [])
            groups = c.lenient(.groups, nil)
            macros = c.lenient(.macros, [])
            automations = c.lenient(.automations, [])
            automationsArmed = c.lenient(.automationsArmed, nil)
            displayConfig = c.lenient(.displayConfig, nil)
            displayPower = c.lenient(.displayPower, nil)
            displayPages = c.lenient(.displayPages, [])
        }

        var decodedDisplayConfig: CsDisplayCfg? { displayConfig.flatMap { Data(hex: $0) }.flatMap { CsDisplayCfg.fromData($0) } }
        var decodedDisplayPower: CsDisplayPower? { displayPower.flatMap { Data(hex: $0) }.flatMap(CsDisplayPower.fromData) }
    }

    struct ControlInterfacesBlock: Codable {
        var uart: String?
        var i2c: String?

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            uart = c.lenient(.uart, nil)
            i2c = c.lenient(.i2c, nil)
        }

        var decodedUart: UartCtrlConfig? { uart.flatMap { Data(hex: $0) }.flatMap(UartCtrlConfig.fromData) }
        var decodedI2c: I2cCtrlConfig? { i2c.flatMap { Data(hex: $0) }.flatMap(I2cCtrlConfig.fromData) }
    }

    /// Radio settings that can be read back.  The Wi-Fi network, its passphrase
    /// and the control token belong to joining and pairing, and are not backed up.
    /// The Wi-Fi country is fixed in the firmware; a country key in a file is ignored.
    struct WirelessBlock: Codable {
        /// The Bluetooth settings bits (the RADIO.WL_SOURCES Bluetooth row, the
        /// same byte the retired RADIO.BT_CONFIG held).  Kept so older builds can restore it.
        var bluetoothConfig: Int?
        /// Every built RADIO.WL_SOURCES row's settings; preferred over `bluetoothConfig` when present.
        var sources: [SourceSettings]?
        /// RADIO.VBAN_NAME, the stream VBAN's auto switch takes; empty is no name.  Absent before VBAN.
        var vbanStreamName: String?

        struct SourceSettings: Codable, Equatable {
            var source: Int
            var settings: Int
        }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            bluetoothConfig = c.lenient(.bluetoothConfig, nil)
            let list = c.lenient(.sources, LossyArray<SourceSettings>()).elements
            sources = list.isEmpty ? nil : list
            vbanStreamName = c.lenient(.vbanStreamName, nil)
        }

        /// What a restore writes, per source.  A file from before the source list
        /// carries only the Bluetooth byte, which is the Bluetooth row.
        var restoreSettings: [SourceSettings] {
            if let sources, !sources.isEmpty { return sources }
            return bluetoothConfig.map { [SourceSettings(source: WirelessSources.bluetooth, settings: $0)] } ?? []
        }
    }
}

extension DeviceBackup {
    /// Matrix inputs of a platform named in a backup, or nil when it names none.
    static func inputCount(platform: String?) -> Int? {
        guard let platform, !platform.isEmpty else { return nil }
        return platform == "RP2040" ? BASE_MATRIX_INPUTS : MAX_MATRIX_INPUTS
    }
}

// MARK: - Wire record helpers

extension CsMacro {
    /// The whole 132-byte record as CS.MACRO returns it: the 36-byte header
    /// then the eight steps.  `fromData` reads exactly this.
    func fullData() -> Data {
        var d = headerData()
        for i in 0..<CS_MAX_MACRO_STEPS {
            d.append(i < steps.count ? steps[i].toData() : CsMacroStep().toData())
        }
        return d
    }
}

extension Data {
    /// Lowercase hex, two digits per byte.
    var hexString: String { map { String(format: "%02x", $0) }.joined() }

    /// Parse hex (either case, whitespace ignored).  Nil on an odd length or
    /// a non-hex digit.
    init?(hex: String) {
        let digits = hex.filter { !$0.isWhitespace }
        guard digits.count % 2 == 0 else { return nil }
        var out = Data(capacity: digits.count / 2)
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        self = out
    }
}

// MARK: - Lenient decoding

/// An array that keeps the elements that decode and drops the rest, so one
/// malformed preset or name cannot cost the whole file.
struct LossyArray<Element: Decodable>: Decodable {
    var elements: [Element] = []

    init() {}

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        while !c.isAtEnd {
            if let e = try? c.decode(Element.self) {
                elements.append(e)
            } else {
                // Step past the bad element; decoding it as anything succeeds.
                _ = try? c.decode(SkipElement.self)
            }
        }
    }

    private struct SkipElement: Decodable {
        init(from decoder: Decoder) throws {}
    }
}

private extension KeyedDecodingContainer {
    /// Missing, null or mistyped keys take `fallback`, as in PresetDocument.
    func lenient<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
    }
}

// MARK: - File I/O

enum DeviceBackupError: LocalizedError {
    case notABackup(String)

    var errorDescription: String? {
        switch self {
        case .notABackup(let detail): return "Not a valid DSPi backup file: \(detail)"
        }
    }
}

enum DeviceBackupFile {

    static func encode(_ backup: DeviceBackup) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(backup)
    }

    /// Unlike a preset document, a newer schema is not refused: the point of
    /// a backup is to get back as much as the running firmware can take.
    static func decode(_ data: Data) throws -> DeviceBackup {
        let backup: DeviceBackup
        do {
            backup = try JSONDecoder().decode(DeviceBackup.self, from: data)
        } catch {
            throw DeviceBackupError.notABackup(error.localizedDescription)
        }
        guard backup.schema > 0 else {
            throw DeviceBackupError.notABackup("no backup data found.")
        }
        return backup
    }
}
