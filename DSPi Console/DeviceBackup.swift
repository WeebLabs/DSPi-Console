import Foundation

/// Everything a device stores, in one `.dspibackup` file: every occupied preset
/// slot as a full `PresetDocument`, plus the device-wide settings that no preset
/// carries (names, modes, control surfaces, control interfaces, wireless sources).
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

    static let currentSchema = 1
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

    /// Settings stored in the preset directory rather than in a slot.  Every
    /// field is optional: nil means the source device did not have it, and the
    /// restore leaves the target's value alone.
    struct DeviceBlock: Codable {
        var name: String?
        var inputSourceNames: [SourceName]?
        var startupMode: Int?
        var defaultSlot: Int?
        var activeSlot: Int?
        var outputConfigMode: Int?
        var masterVolumeMode: Int?
        /// The stored independent master volume.  Only meaningful, and only
        /// written, while the master-volume mode is independent.
        var savedMasterVolumeDb: Float?
        var outputLatencyId: Int?
        /// Board-level in the firmware's directory, so it lives here and not
        /// in the presets.
        var dacHwMute: PresetDocument.DacHwMuteBlock?
        /// The device-wide IO block, written only while the output-config mode
        /// is independent (in the other mode every preset carries its own).
        var outputConfig: OutputConfigBlock?

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.lenient(.name, nil)
            inputSourceNames = c.lenient(.inputSourceNames, nil as LossyArray<SourceName>?)?.elements
            startupMode = c.lenient(.startupMode, nil)
            defaultSlot = c.lenient(.defaultSlot, nil)
            activeSlot = c.lenient(.activeSlot, nil)
            outputConfigMode = c.lenient(.outputConfigMode, nil)
            masterVolumeMode = c.lenient(.masterVolumeMode, nil)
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

    /// The independent-mode IO configuration: pins and clocks, the output
    /// limiters (by output index) and the AC-3 / DTS decode settings, which
    /// the firmware stores together.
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

    /// Wire records as hex, indexed by slot.  Struct sizes are stable across
    /// caps versions (newer fields were carved from reserved bytes), except
    /// groups, which shrank from 40 to 36 bytes at caps v27.
    struct ControlSurfacesBlock: Codable {
        var capsVersion: Int = 0
        var bindings: [String] = []
        var names: [String] = []
        var irCommands: [String] = []
        var groups: [String] = []
        var macros: [String] = []
        var displayConfig: String?
        var displayPages: [String] = []

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            capsVersion = c.lenient(.capsVersion, 0)
            bindings = c.lenient(.bindings, [])
            names = c.lenient(.names, [])
            irCommands = c.lenient(.irCommands, [])
            groups = c.lenient(.groups, [])
            macros = c.lenient(.macros, [])
            displayConfig = c.lenient(.displayConfig, nil)
            displayPages = c.lenient(.displayPages, [])
        }

        // Decoded views.  A record that does not parse reads as empty.
        var decodedBindings: [CsBinding] { bindings.map { Data(hex: $0).flatMap(CsBinding.fromData) ?? CsBinding() } }
        var decodedIrCommands: [IrCommand] { irCommands.map { Data(hex: $0).flatMap(IrCommand.fromData) ?? IrCommand() } }
        /// Backups before caps v27 hold typed 40-byte groups; `inputCount` is the
        /// target device's, which an old output-only mask is shifted past.
        func decodedGroups(inputCount: Int) -> [CsGroup] {
            groups.map { Data(hex: $0).flatMap { CsGroup.decodeStored($0, inputCount: inputCount) } ?? CsGroup() }
        }
        var decodedMacros: [CsMacro] { macros.map { Data(hex: $0).flatMap(CsMacro.fromData) ?? CsMacro() } }
        var decodedDisplayConfig: CsDisplayCfg? { displayConfig.flatMap { Data(hex: $0) }.flatMap { CsDisplayCfg.fromData($0) } }
        var decodedDisplayPages: [CsDisplayPage] { displayPages.map { Data(hex: $0).flatMap(CsDisplayPage.fromData) ?? CsDisplayPage() } }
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
