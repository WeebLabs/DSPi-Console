//
//  BitstreamDecode.swift
//  DSPi Console
//
//  AC-3 and DTS core decoding on the S/PDIF input (firmware 1.1.7, wire V37).
//  The firmware's ac3_decoding_spec.md is the contract: INPUT.DECODE_CONFIG
//  holds three settings, INPUT.SPDIF_RX_BITSTREAM_STATUS reports what the
//  receiver sees, and NOTIFY_EVT_SPDIF_FORMAT announces every change of format,
//  mute or decode state.  Decoding runs on RP2350 only; RP2040 detects and
//  mutes bitstreams and round-trips the settings without effect.
//

import Foundation

// MARK: - Wire constants

/// WireDecodeParams (V37): enabled, drc_mode and dialnorm_mode, each stored
/// plus one so an all-zero section from an older host reads as "absent", then
/// five reserved bytes.  The last section, so it ends the image.
let BULK_DECODE_OFFSET: Int        = 6284
let WIRE_DECODE_PARAMS_SIZE: Int   = 8

let DECODE_DRC_OFF: UInt8  = 0
let DECODE_DRC_FULL: UInt8 = 1
let DECODE_DRC_HALF: UInt8 = 2

let DECODE_DIALNORM_IGNORE: UInt8 = 0
let DECODE_DIALNORM_APPLY: UInt8  = 1

/// INPUT.DECODE_CONFIG payload and reply size.
let DECODE_CONFIG_SIZE: Int = 4
/// INPUT.SPDIF_RX_BITSTREAM_STATUS reply size.
let SPDIF_BITSTREAM_STATUS_SIZE: Int = 16

/// Pushed when the S/PDIF input's format, mute or decode state changes.
/// 8 bytes: v2 header, then format, data_type, muted, bs_flags.
let NOTIFY_EVT_SPDIF_FORMAT: UInt8 = 0x0E

let SPDIF_FORMAT_PCM: UInt8   = 0
let SPDIF_FORMAT_AC3: UInt8   = 1
let SPDIF_FORMAT_DTS: UInt8   = 2
let SPDIF_FORMAT_OTHER: UInt8 = 3

let SPDIF_BS_FLAG_NON_AUDIO: UInt8     = 0x01
let SPDIF_BS_FLAG_PC_ERROR: UInt8      = 0x02
let SPDIF_BS_FLAG_DECODE_ACTIVE: UInt8 = 0x04

/// Inputs a decoded stream fills, in the firmware's fixed order.
let DECODED_INPUT_CHANNELS: Int = 6
let DECODED_CHANNEL_LABELS = ["L", "R", "C", "LFE", "Ls", "Rs"]

// MARK: - Settings

/// The three decode settings.  They follow output_config_mode like the output
/// limiter: saved with each preset in with-preset mode, in the directory
/// (STORE.SAVE_OUTPUT_CONFIG) in independent mode.
struct DecodeConfig: Equatable {
    var enabled: Bool = true
    var drcMode: UInt8 = DECODE_DRC_FULL
    var dialnormMode: UInt8 = DECODE_DIALNORM_APPLY

    static let defaults = DecodeConfig()

    /// The 4-byte INPUT.DECODE_CONFIG payload.  The firmware refuses an
    /// out-of-range field, so values are clamped before they are sent.
    var payload: Data {
        Data([enabled ? 1 : 0,
              min(drcMode, DECODE_DRC_HALF),
              min(dialnormMode, DECODE_DIALNORM_APPLY),
              0])
    }

    /// Parse an INPUT.DECODE_CONFIG reply.  Out-of-range values read as the
    /// defaults, the rule the firmware applies to a bulk section.
    static func fromData(_ data: Data) -> DecodeConfig? {
        guard data.count >= DECODE_CONFIG_SIZE else { return nil }
        let b = data.startIndex
        var c = DecodeConfig()
        c.enabled = data[b] != 0
        c.drcMode = data[b + 1] <= DECODE_DRC_HALF ? data[b + 1] : DECODE_DRC_FULL
        c.dialnormMode = data[b + 2] <= DECODE_DIALNORM_APPLY ? data[b + 2] : DECODE_DIALNORM_APPLY
        return c
    }

    /// Parse the plus-one bulk section.  Each 0 (absent) or out-of-range field
    /// takes its default.
    static func fromBulk(_ data: Data, at offset: Int) -> DecodeConfig {
        var c = DecodeConfig()
        guard data.count >= offset + 3 else { return c }
        let b = data.startIndex + offset
        let en = data[b], drc = data[b + 1], dn = data[b + 2]
        if en == 1 || en == 2 { c.enabled = en == 2 }
        if (1...3).contains(drc) { c.drcMode = drc - 1 }
        if dn == 1 || dn == 2 { c.dialnormMode = dn - 1 }
        return c
    }
}

// MARK: - Status

/// INPUT.SPDIF_RX_BITSTREAM_STATUS, the 16-byte view of the S/PDIF receiver.
/// Bytes 4..15 change with every burst, so the notify event carries only the
/// first four; the rest are one read away.
struct SpdifBitstreamStatus: Equatable {
    var format: UInt8 = SPDIF_FORMAT_PCM
    var dataType: UInt8 = 0xFF
    var muted: Bool = false
    var flags: UInt8 = 0
    var burstLength: UInt16 = 0
    var burstPeriod: UInt16 = 0
    var burstCount: UInt32 = 0
    var decodeCpuPct: UInt8 = 0
    /// AC-3: the stream's dialnorm field (0 means -31 dB, n means -n dB).
    /// DTS: the dialogue normalisation attenuation in dB.
    var dialnorm: UInt8 = 0
    var acmodFlags: UInt8 = 0
    var lateBlocks: UInt8 = 0

    static func fromData(_ data: Data) -> SpdifBitstreamStatus? {
        guard data.count >= SPDIF_BITSTREAM_STATUS_SIZE else { return nil }
        let b = data.startIndex
        func u16(_ o: Int) -> UInt16 { UInt16(data[b + o]) | (UInt16(data[b + o + 1]) << 8) }
        var s = SpdifBitstreamStatus()
        s.format = data[b]
        s.dataType = data[b + 1]
        s.muted = data[b + 2] != 0
        s.flags = data[b + 3]
        s.burstLength = u16(4)
        s.burstPeriod = u16(6)
        s.burstCount = UInt32(u16(8)) | (UInt32(u16(10)) << 16)
        s.decodeCpuPct = data[b + 12]
        s.dialnorm = data[b + 13]
        s.acmodFlags = data[b + 14]
        s.lateBlocks = data[b + 15]
        return s
    }

    /// Fold in a NOTIFY_EVT_SPDIF_FORMAT packet's four state bytes.  A return
    /// to PCM also clears the codec fields, which the firmware zeroes when the
    /// decoder resets.
    mutating func apply(format: UInt8, dataType: UInt8, muted: Bool, flags: UInt8) {
        self.format = format
        self.dataType = dataType
        self.muted = muted
        self.flags = flags
        if format == SPDIF_FORMAT_PCM && !muted {
            decodeCpuPct = 0; dialnorm = 0; acmodFlags = 0; lateBlocks = 0
        }
    }

    /// Inputs 0-5 carry decoded audio.
    var isDecoding: Bool { flags & SPDIF_BS_FLAG_DECODE_ACTIVE != 0 }

    /// Any bitstream present, decoded or muted.
    var isBitstream: Bool { format != SPDIF_FORMAT_PCM || muted }

    var codecName: String {
        switch format {
        case SPDIF_FORMAT_AC3: return "AC-3"
        case SPDIF_FORMAT_DTS: return "DTS"
        case SPDIF_FORMAT_OTHER: return "Bitstream"
        default: return "PCM"
        }
    }

    /// "5.1", "2.0", "3/1 + LFE" from liba52's acmod encoding (DTS layouts
    /// map to the same codes).  Nil before the first decoded frame.
    var layoutString: String? {
        guard isDecoding else { return nil }
        let lfe = acmodFlags & 0x10 != 0
        let base: String
        switch acmodFlags & 0x0F {
        case 0:  base = "Dual Mono"
        case 1:  base = "1.0"
        case 2:  base = "2.0"
        case 3:  base = "3/0"
        case 4:  base = "2/1"
        case 5:  base = "3/1"
        case 6:  base = "2/2"
        case 7:  return lfe ? "5.1" : "5.0"
        case 10: base = "2.0 Matrix Surround"
        default: return nil
        }
        if !lfe { return base }
        switch acmodFlags & 0x0F {
        case 1: return "1.1"
        case 2: return "2.1"
        default: return "\(base) + LFE"
        }
    }

    /// Short source badge: "PCM", "AC-3 5.1", "DTS 2.0", "DTS (muted)".
    var badge: String {
        if isDecoding {
            if let layout = layoutString { return "\(codecName) \(layout)" }
            return codecName
        }
        if muted { return "\(codecName) (muted)" }
        return codecName
    }

    /// One line saying why a stream is silent, or nil when nothing is muted.
    /// `decodeEnabled` and `canDecode` (RP2350) tell a switched-off decoder
    /// and a part without one apart from a format no decoder handles.
    func muteReason(decodeEnabled: Bool, canDecode: Bool) -> String? {
        guard muted else { return nil }
        let decodable = format == SPDIF_FORMAT_AC3
            || (format == SPDIF_FORMAT_DTS && dataType != 12 && dataType != 13)
        if decodable && !canDecode {
            return "\(codecName) is detected and muted. Decoding needs an RP2350 device."
        }
        if decodable && !decodeEnabled {
            return "\(codecName) is muted because decoding is switched off."
        }
        if format == SPDIF_FORMAT_DTS {
            return "This DTS stream is a type the device does not decode (only DTS core with 512-sample frames is), so it plays as silence."
        }
        if format == SPDIF_FORMAT_OTHER {
            return "An encoded stream the device does not decode is muted so it never plays as noise."
        }
        return "\(codecName) is muted."
    }
}

// MARK: - Commands

extension DSPViewModel {

    /// Read INPUT.DECODE_CONFIG.  A failed read on firmware older than V37
    /// means no feature, which hides the settings; on V37 (the bulk image
    /// already proved support) it is transient and changes nothing.  Also
    /// refreshes the bitstream status.
    func fetchDecodeConfig() {
        guard let d = transport.getData(VC.INPUT.DECODE_CONFIG, length: UInt16(DECODE_CONFIG_SIZE)),
              let config = DecodeConfig.fromData(d) else {
            DispatchQueue.main.async {
                guard self.firmwareWireFormatVersion < 37 else { return }
                self.decodeConfigSupported = false
                self.publishBitstreamStatus(SpdifBitstreamStatus())
            }
            return
        }
        DispatchQueue.main.async {
            self.decodeConfigSupported = true
            if self.decodeConfig != config { self.decodeConfig = config }
        }
        fetchBitstreamStatus()
    }

    /// Write all three settings.  The UI is updated first; a refusal re-reads
    /// the device through DeviceRefusal like every other `send`.  Main thread.
    func setDecodeConfig(_ config: DecodeConfig) {
        guard decodeConfigSupported, config != decodeConfig else { return }
        decodeConfig = config
        transport.send(VC.INPUT.DECODE_CONFIG, data: config.payload)
    }

    /// Read INPUT.SPDIF_RX_BITSTREAM_STATUS.  Any thread.
    func fetchBitstreamStatus() {
        guard let d = transport.getData(VC.INPUT.SPDIF_RX_BITSTREAM_STATUS,
                                        length: UInt16(SPDIF_BITSTREAM_STATUS_SIZE)),
              let status = SpdifBitstreamStatus.fromData(d) else { return }
        DispatchQueue.main.async { self.publishBitstreamStatus(status) }
    }

    /// Publish a new status, re-deriving the strip layout when decoding starts
    /// or stops (two inputs become six or back).  Main thread.
    func publishBitstreamStatus(_ status: SpdifBitstreamStatus) {
        guard status != bitstreamStatus else { return }
        let wasDecoding = bitstreamStatus.isDecoding
        bitstreamStatus = status
        if wasDecoding != status.isDecoding, Self.isSpdifSource(inputSource) {
            resetDefaultVisibility()
        }
    }

    /// Apply a decode setting the device announced (PARAM_CHANGED at
    /// BULK_DECODE_OFFSET..+2, stored plus one).  Returns false for any other
    /// offset.
    func applyNotifiedDecodeParam(offset: Int, payload: Data) -> Bool {
        guard offset >= BULK_DECODE_OFFSET, offset < BULK_DECODE_OFFSET + 3,
              let raw = payload.first, raw != 0 else { return false }
        var c = decodeConfig
        switch offset - BULK_DECODE_OFFSET {
        case 0: if raw <= 2 { c.enabled = raw == 2 }
        case 1: if raw <= 3 { c.drcMode = raw - 1 }
        default: if raw <= 2 { c.dialnormMode = raw - 1 }
        }
        decodeConfigSupported = true
        if c != decodeConfig { decodeConfig = c }
        return true
    }
}
