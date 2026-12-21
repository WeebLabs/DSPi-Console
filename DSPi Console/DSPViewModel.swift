import SwiftUI
import Combine

// MARK: - GPIO pin display
//
// The device owns every pin rule (pin_availability_query_spec.md); the app
// only names what it reports.  See PinAvailability.swift and PinMap.swift.
/// What a claimed GPIO is doing, for grouping on the Overview page.  Kept
/// beside the claim itself so display code never has to infer a category by
/// matching on the owner's name.
enum PinRole: Int, Comparable {
    case output, clock, input, control, utility
    static func < (a: PinRole, b: PinRole) -> Bool { a.rawValue < b.rawValue }
}

/// One GPIO and the feature holding it.  `label` is the same owner name pin
/// pickers have always shown in conflict messages.
struct PinAssignment: Equatable {
    let pin: UInt8
    let label: String
    let role: PinRole
}


// MARK: - DAC Hardware Mute Config
//
// 16-byte wire-format struct mirroring firmware `DacHwMuteConfig` in
// `dac_hardware_mute_spec.md` §4.1.  Stored in the firmware's directory
// sector (board-level config — not per preset).  A single shared GPIO
// drives the DAC's MUTE input; pipeline reset is global so there's no
// per-slot granularity (installations with multiple DACs wire their
// MUTE pins together to one RP2 GPIO).
//
// Byte layout:
//   0:    enabled
//   1:    active_low
//   2:    pin (0xFF = none)
//   3:    reserved0 (alignment for hold_ms)
//   4-5:  hold_ms  (little-endian)
//   6-7:  release_ms (little-endian)
//   8-15: reserved
struct DacHwMuteConfig: Equatable {
    var enabled: Bool = false
    var activeLow: Bool = true
    var pin: UInt8 = DAC_HW_MUTE_PIN_NONE
    var holdMs: UInt16 = 0
    var releaseMs: UInt16 = 0

    /// Serialize to the 16-byte wire layout.  Reserved bytes are zero-filled.
    func toData() -> Data {
        var d = Data(count: 16)
        d[0] = enabled ? 1 : 0
        d[1] = activeLow ? 1 : 0
        d[2] = pin
        d[3] = 0  // reserved0 alignment
        d[4] = UInt8(holdMs & 0xFF)
        d[5] = UInt8((holdMs >> 8) & 0xFF)
        d[6] = UInt8(releaseMs & 0xFF)
        d[7] = UInt8((releaseMs >> 8) & 0xFF)
        return d
    }

    /// Parse the 16-byte wire layout.  Returns nil if too short.
    static func fromData(_ data: Data) -> DacHwMuteConfig? {
        guard data.count >= 16 else { return nil }
        let base = data.startIndex
        return DacHwMuteConfig(
            enabled:   data[base + 0] != 0,
            activeLow: data[base + 1] != 0,
            pin:       data[base + 2],
            holdMs:    UInt16(data[base + 4]) | (UInt16(data[base + 5]) << 8),
            releaseMs: UInt16(data[base + 6]) | (UInt16(data[base + 7]) << 8)
        )
    }
}

// MARK: - Output Latency
//
// Wire structs for OUTPUT.LATENCY_*, mirroring firmware
// `OutputLatencyStatus` and `OutputLatencyOptionWire` (config.h).  Packed,
// little-endian.
//
// Status (12 bytes):
//   0:     requested_id   (stored option)
//   1:     effective_id   (option in force; a stream-only request on USB differs)
//   2-3:   effective_us   (ring fill target at the current rate, ceiling applied)
//   4-5:   target_frames
//   6-7:   batch_frames   (stream-input batch at the current rate)
//   8:     pending        (1 until a SET has fully applied)
//   9:     option_count
//   10-11: reserved
struct OutputLatencyStatus: Equatable {
    var requestedId: UInt8 = 0
    var effectiveId: UInt8 = 0
    var effectiveUs: UInt16 = 0
    var targetFrames: UInt16 = 0
    var batchFrames: UInt16 = 0
    var pending: Bool = false
    var optionCount: UInt8 = 0

    static func fromData(_ data: Data) -> OutputLatencyStatus? {
        guard data.count >= OUTPUT_LATENCY_STATUS_SIZE else { return nil }
        let b = data.startIndex
        func u16(_ o: Int) -> UInt16 { UInt16(data[b + o]) | (UInt16(data[b + o + 1]) << 8) }
        return OutputLatencyStatus(
            requestedId:  data[b + 0],
            effectiveId:  data[b + 1],
            effectiveUs:  u16(2),
            targetFrames: u16(4),
            batchFrames:  u16(6),
            pending:      data[b + 8] != 0,
            optionCount:  data[b + 9]
        )
    }
}

// One option table entry (8 bytes):
//   0:   id
//   1:   flags         (OUTPUT_LATENCY_FLAG_* | OUTPUT_LATENCY_WIRE_AVAILABLE)
//   2-3: latency_us    (nominal ring fill target)
//   4-5: batch_us      (nominal stream-input batch)
//   6-7: effective_us  (what selecting it gives now, source and rate applied)
struct OutputLatencyOption: Equatable, Identifiable {
    var id: UInt8
    var flags: UInt8
    var latencyUs: UInt16
    var batchUs: UInt16
    var effectiveUs: UInt16

    var streamOnly: Bool { flags & OUTPUT_LATENCY_FLAG_STREAM_ONLY != 0 }
    /// Refused by the device while any output slot is PWM.
    var notPWM: Bool { flags & OUTPUT_LATENCY_FLAG_NOT_PWM != 0 }
    /// False when the active source runs this option as a different one.
    var available: Bool { flags & OUTPUT_LATENCY_WIRE_AVAILABLE != 0 }

    /// Parse a whole table reply; a trailing partial entry is dropped.
    static func tableFromData(_ data: Data) -> [OutputLatencyOption] {
        let b = data.startIndex
        func u16(_ o: Int) -> UInt16 { UInt16(data[b + o]) | (UInt16(data[b + o + 1]) << 8) }
        return (0..<(data.count / OUTPUT_LATENCY_OPTION_SIZE)).map { i in
            let o = i * OUTPUT_LATENCY_OPTION_SIZE
            return OutputLatencyOption(id: data[b + o], flags: data[b + o + 1],
                                       latencyUs: u16(o + 2), batchUs: u16(o + 4),
                                       effectiveUs: u16(o + 6))
        }
    }
}

/// "0.67 ms", "4 ms", "3.66 ms": whole milliseconds without decimals.
func formatLatencyMs(_ us: UInt16) -> String {
    let ms = Double(us) / 1000
    if us % 1000 == 0 { return "\(Int(ms)) ms" }
    return String(format: "%.2f ms", ms)
}

// MARK: - ADAT Bulk Output Status
//
// 8-byte wire-format struct mirroring firmware `AdatStatus`
// (OUTPUT.ADAT_TX_STATUS, adat_output_spec.md §"AdatStatus").  Packed,
// little-endian.  RP2040 returns all zeros.
//
// Byte layout:
//   0:   enabled  (configured/persisted intent)
//   1:   active   (stream currently running)
//   2:   pin      (configured data GPIO)
//   3:   rate_ok  (current sample rate is 44.1/48 kHz)
//   4-5: resync_count (u16, stream restarts since boot)
//   6-7: slip_count   (u16, emergency local resyncs; should stay 0)
struct AdatStatus: Equatable {
    var enabled: Bool = false
    var active: Bool = false
    var pin: UInt8 = 0
    var rateOk: Bool = false
    var resyncCount: UInt16 = 0
    var slipCount: UInt16 = 0

    /// Parse the 8-byte wire layout.  Returns nil if too short.
    static func fromData(_ data: Data) -> AdatStatus? {
        guard data.count >= 8 else { return nil }
        let base = data.startIndex
        return AdatStatus(
            enabled:     data[base + 0] != 0,
            active:      data[base + 1] != 0,
            pin:         data[base + 2],
            rateOk:      data[base + 3] != 0,
            resyncCount: UInt16(data[base + 4]) | (UInt16(data[base + 5]) << 8),
            slipCount:   UInt16(data[base + 6]) | (UInt16(data[base + 7]) << 8)
        )
    }

    /// User-facing one-line state description for the Settings status row.
    var stateString: String {
        if !enabled { return "Disabled" }
        if active { return "Streaming" }
        if !rateOk { return "Suspended (rate above 48 kHz)" }
        return "Enabled"
    }

    /// Colored-dot tint for the Stats window state row (mirrors SpdifRxStatus).
    var stateColor: Color {
        if !enabled { return .gray }
        if active { return .green }
        if !rateOk { return .orange }   // enabled but suspended above 48 kHz
        return .yellow                  // enabled, waiting to (re)start
    }
}

// MARK: - I2S Clock-Slave Status Data Model
//
// 16-byte I2sSlaveStatusPacket from CLOCK.I2S_SLAVE_STATUS, little-
// endian.  Mirrors the SPDIF RX lock state machine but for the I2S clock-slave
// role (external master drives BCK/LRCLK; the rate is auto-detected).  See
// Documentation/Features/i2s_slave_input_spec.md §4.  Layout:
//   0:    state       (I2sSlaveState 0-3)
//   1:    clock_mode  (live mode 0=master / 1=slave)
//   2:    lock_count  (locks since boot, saturates 255)
//   3:    loss_count  (losses since boot, saturates 255)
//   4-7:  detected_rate (snapped Hz 44100/48000/96000; 0 unless LOCKED)
//   8-11: measured_hz (raw measured external rate; 0 when no clocks)
//   12-15: reserved
struct I2sSlaveStatus: Equatable {
    var state: UInt8 = 0          // 0=INACTIVE, 1=ACQUIRING, 2=RELOCKING, 3=LOCKED
    var clockMode: UInt8 = 0      // 0=master, 1=slave (live)
    var lockCount: UInt8 = 0
    var lossCount: UInt8 = 0
    var detectedRate: UInt32 = 0
    var measuredHz: UInt32 = 0

    /// Parse the 16-byte wire layout.  Returns nil if too short.
    static func fromData(_ data: Data) -> I2sSlaveStatus? {
        guard data.count >= 16 else { return nil }
        let base = data.startIndex
        func u32(_ off: Int) -> UInt32 {
            UInt32(data[base + off]) | (UInt32(data[base + off + 1]) << 8)
                | (UInt32(data[base + off + 2]) << 16) | (UInt32(data[base + off + 3]) << 24)
        }
        return I2sSlaveStatus(
            state:        data[base + 0],
            clockMode:    data[base + 1],
            lockCount:    data[base + 2],
            lossCount:    data[base + 3],
            detectedRate: u32(4),
            measuredHz:   u32(8)
        )
    }

    var isSlave: Bool { clockMode == I2S_CLOCK_MODE_SLAVE }
    var isLocked: Bool { state == 3 }

    /// User-facing one-line state description.  ACQUIRING / RELOCKING /
    /// INACTIVE all collapse to "waiting for external clock" per spec §7.
    var stateString: String {
        switch state {
        case 0: return "Inactive"
        case 1: return "Acquiring"
        case 2: return "Relocking"
        case 3: return "Locked"
        default: return "Unknown (\(state))"
        }
    }

    /// Colored-dot tint mirroring SpdifRxStatus (gray / yellow / orange / green).
    var stateColor: Color {
        switch state {
        case 0: return .gray
        case 1: return .yellow
        case 2: return .orange
        case 3: return .green
        default: return .gray
        }
    }

    /// Snapped locked rate for display; "-" until LOCKED.
    var detectedRateString: String {
        guard isLocked, detectedRate > 0 else { return "-" }
        return String(format: "%.1f kHz", Double(detectedRate) / 1000.0)
    }

    /// Raw measured external rate for diagnostics; "-" when no clocks at all.
    var measuredHzString: String {
        guard measuredHz > 0 else { return "-" }
        return String(format: "%.1f kHz", Double(measuredHz) / 1000.0)
    }
}

// MARK: - ADAT Input Status Data Model
//
// 20-byte AdatInputStatusPacket from INPUT.ADAT_RX_STATUS, little-
// endian.  The lock FSM mirrors the SPDIF/I2S input receivers but for the
// 8-channel ADAT lightpipe.  RP2040 returns all zeros.  See
// Documentation/Features/adat_input_spec.md.  Layout:
//   0:     state       (AdatInputState 0-4)
//   1:     clock_mode  (live mode 0=master / 1=slave)
//   2:     enabled     (configured enable)
//   3:     pin         (configured RX GPIO; 0xFF = unset)
//   4:     rate_ok     (0 while parked because the device rate is above 48 kHz)
//   5:     lock_count  (locks since input start, saturates 255)
//   6:     loss_count  (lock losses since input start, saturates 255)
//   7:     slip_count  (losses caused by header-verification failure)
//   8-9:   header_err  (u16, cumulative header mismatches; wraps)
//   10-11: reserved
//   12-15: detected_rate (Hz; slave: snapped wire rate, master: device rate; 0 unknown)
//   16-19: measured_hz   (slave: raw measured wire rate; 0 in master mode)
struct AdatInputStatus: Equatable {
    var state: UInt8 = 0          // 0=INACTIVE,1=ACQUIRING,2=SYNCING,3=LOCKED,4=RELOCKING
    var clockMode: UInt8 = 0      // 0=master, 1=slave (live)
    var enabled: Bool = false
    var pin: UInt8 = ADAT_INPUT_PIN_UNSET
    var rateOk: Bool = false
    var lockCount: UInt8 = 0
    var lossCount: UInt8 = 0
    var slipCount: UInt8 = 0
    var headerErr: UInt16 = 0
    var detectedRate: UInt32 = 0
    var measuredHz: UInt32 = 0

    /// Parse the 20-byte wire layout.  Returns nil if too short.
    static func fromData(_ data: Data) -> AdatInputStatus? {
        guard data.count >= 20 else { return nil }
        let base = data.startIndex
        func u16(_ off: Int) -> UInt16 {
            UInt16(data[base + off]) | (UInt16(data[base + off + 1]) << 8)
        }
        func u32(_ off: Int) -> UInt32 {
            UInt32(data[base + off]) | (UInt32(data[base + off + 1]) << 8)
                | (UInt32(data[base + off + 2]) << 16) | (UInt32(data[base + off + 3]) << 24)
        }
        return AdatInputStatus(
            state:        data[base + 0],
            clockMode:    data[base + 1],
            enabled:      data[base + 2] != 0,
            pin:          data[base + 3],
            rateOk:       data[base + 4] != 0,
            lockCount:    data[base + 5],
            lossCount:    data[base + 6],
            slipCount:    data[base + 7],
            headerErr:    u16(8),
            detectedRate: u32(12),
            measuredHz:   u32(16)
        )
    }

    var isSlave: Bool { clockMode == ADAT_INPUT_CLOCK_MODE_SLAVE }
    var isLocked: Bool { state == 3 }   // LOCKED

    /// User-facing one-line state description.
    var stateString: String {
        switch state {
        case 0: return "Inactive"
        case 1: return "Acquiring"
        case 2: return "Syncing"
        case 3: return "Locked"
        case 4: return "Relocking"
        default: return "Unknown (\(state))"
        }
    }

    /// Colored-dot tint mirroring the SPDIF / I2S input indicators.
    var stateColor: Color {
        switch state {
        case 0: return .gray
        case 1, 2: return .yellow
        case 3: return .green
        case 4: return .orange
        default: return .gray
        }
    }

    /// Locked / detected rate for display; "-" when unknown or parked.
    var detectedRateString: String {
        guard detectedRate > 0 else { return "-" }
        return String(format: "%.1f kHz", Double(detectedRate) / 1000.0)
    }

    /// Raw measured wire rate (slave diagnostics); "-" when unmeasured.
    var measuredHzString: String {
        guard measuredHz > 0 else { return "-" }
        return String(format: "%.1f kHz", Double(measuredHz) / 1000.0)
    }
}

// MARK: - External Control Interface Configs
//
// 8-byte wire-format structs mirroring firmware `UartCtrlConfig` /
// `I2cCtrlConfig` / `CtrlIfaceStatus` in control_interfaces_spec.md §2.1.
// These configure the UART and I2C-target control transports that expose the
// full vendor-command surface to an external microcontroller.  They are
// device-level (stored in the preset directory, survive factory reset) and are
// configured over USB only - the very transport being reconfigured can never
// lock itself out.  All fields little-endian, packed, no padding.

/// UART control interface configuration (8 bytes).  Framing is fixed 8N1;
/// only the baud rate and the notify-enable flag are configurable.
struct UartCtrlConfig: Equatable {
    var enabled: Bool = false
    var txPin: UInt8 = UART_CTRL_TX_PIN_DEFAULT   // pin % 4 == 0 (UARTx TX mux)
    var rxPin: UInt8 = UART_CTRL_RX_PIN_DEFAULT   // pin % 4 == 1 (same instance RX)
    var notifyEnable: Bool = false                // push type-0x40 notification frames
    var baud: UInt32 = UART_CTRL_BAUD_DEFAULT     // 9600 .. 1000000

    /// Serialize to the 8-byte wire layout.
    func toData() -> Data {
        var d = Data(count: 8)
        d[0] = enabled ? 1 : 0
        d[1] = txPin
        d[2] = rxPin
        d[3] = notifyEnable ? 1 : 0
        d[4] = UInt8(baud & 0xFF)
        d[5] = UInt8((baud >> 8) & 0xFF)
        d[6] = UInt8((baud >> 16) & 0xFF)
        d[7] = UInt8((baud >> 24) & 0xFF)
        return d
    }

    /// Parse the 8-byte wire layout.  Returns nil if too short.
    static func fromData(_ data: Data) -> UartCtrlConfig? {
        guard data.count >= 8 else { return nil }
        let base = data.startIndex
        return UartCtrlConfig(
            enabled:      data[base + 0] != 0,
            txPin:        data[base + 1],
            rxPin:        data[base + 2],
            notifyEnable: data[base + 3] != 0,
            baud:         UInt32(data[base + 4])
                        | (UInt32(data[base + 5]) << 8)
                        | (UInt32(data[base + 6]) << 16)
                        | (UInt32(data[base + 7]) << 24)
        )
    }
}

/// I2C-target control interface configuration (8 bytes).  Bus speed and
/// clock-stretch behavior are controller-side properties and are not stored.
struct I2cCtrlConfig: Equatable {
    var enabled: Bool = false
    var sdaPin: UInt8 = I2C_CTRL_SDA_PIN_DEFAULT   // even (I2Cx SDA mux)
    var sclPin: UInt8 = I2C_CTRL_SCL_PIN_DEFAULT   // next odd GPIO (same instance SCL)
    var address: UInt8 = I2C_CTRL_ADDR_DEFAULT     // 7-bit, 0x08 .. 0x77

    /// Serialize to the 8-byte wire layout.  Reserved bytes are zero-filled.
    func toData() -> Data {
        var d = Data(count: 8)
        d[0] = enabled ? 1 : 0
        d[1] = sdaPin
        d[2] = sclPin
        d[3] = address
        return d  // bytes 4-7 reserved (0)
    }

    /// Parse the 8-byte wire layout.  Returns nil if too short.
    static func fromData(_ data: Data) -> I2cCtrlConfig? {
        guard data.count >= 8 else { return nil }
        let base = data.startIndex
        return I2cCtrlConfig(
            enabled: data[base + 0] != 0,
            sdaPin:  data[base + 1],
            sclPin:  data[base + 2],
            address: data[base + 3]
        )
    }
}

/// XPORT.STATUS response (8 bytes).  `*_lastStatus` is the
/// PIN_CONFIG_* outcome of the most recent SET; `*_live` is 1 when the
/// peripheral is actually up and listening (0 if a stored-but-enabled config's
/// pins collide with the current output wiring at boot).
struct CtrlIfaceStatus: Equatable {
    var uartLastStatus: UInt8 = 0
    var uartLive: Bool = false
    var i2cLastStatus: UInt8 = 0
    var i2cLive: Bool = false
    var protoVersion: UInt8 = 0

    static func fromData(_ data: Data) -> CtrlIfaceStatus? {
        guard data.count >= 8 else { return nil }
        let base = data.startIndex
        return CtrlIfaceStatus(
            uartLastStatus: data[base + 0],
            uartLive:       data[base + 1] != 0,
            i2cLastStatus:  data[base + 2],
            i2cLive:        data[base + 3] != 0,
            protoVersion:   data[base + 4]
        )
    }
}

// MARK: - Control Surfaces
//
// Wire-format structs mirroring firmware `control_surfaces.h`
// (control_surfaces_spec.md §2).  All packed, little-endian, no padding.  A
// binding attaches one physical component (CsType) to one firmware parameter
// (CsNoun) through one operation (CsAction) on one or two GPIOs.  The config
// is device-global (stored in the preset directory; survives factory reset).

/// One user-wired control binding (24 bytes, capability format v2).  The same
/// bytes appear on the wire (CS.BINDING) and in flash.  Numeric
/// operands are unit-encoded per the noun's unit (spec §2.1): dB / Q / percent
/// as signed 8.8 fixed point, Hz as a plain integer, enum/bool as plain ints.
struct CsBinding: Equatable {
    var type: UInt8 = 0                 // Byte 0: CsType; 0 (CS_TYPE_NONE) = slot cleared
    var noun: UInt8 = 0                 // Byte 1: CsNoun
    var action: UInt8 = 0              // Byte 2: CsAction
    var flags: UInt8 = 0              // Byte 3: CS_FLAG_* bitfield
    var gpio0: UInt8 = 0             // Byte 4: primary GPIO
    // Byte 5: second GPIO (encoders); CS_GPIO_UNUSED (0xFF) for a configured
    // single-pin component.  The default is 0 so a default-constructed
    // CsBinding() is the all-zero "cleared slot" blob the device stores
    // (spec §8.3) - a configured single-pin binding sets this to 0xFF explicitly.
    var gpio1: UInt8 = 0
    var event: UInt8 = 0            // Byte 6: CsEvent (buttons: press/long/double); 0 for other types
    var target: UInt8 = 0          // Byte 7: channel address for targeted nouns; 0 otherwise
    var index: UInt8 = 0           // Byte 8: filter band for CS_TARGET_DSP_BAND nouns; 0 otherwise
    // Byte 9: per-LED brightness ceiling (caps v12, spec §6.6), carved from the
    // former reserved byte.  Percent 1-100 scaling the final PWM duty, so a
    // meter keeps its whole sweep and only its top end moves; 0 = unset = full.
    // CS_TYPE_LED_PWM only - any other type must write 0 or the device rejects
    // the binding, as a pre-v12 device does for any non-zero value at all.
    var baseBright: UInt8 = 0
    var value: Int16 = 0           // Bytes 10-11: SET/MOMENTARY target, IND_EQUALS/IND_ABOVE comparand
    var step: Int16 = 0            // Bytes 12-13: STEP/INC/DEC size; 0 = the unit default
    var rangeMin: Int16 = 0       // Bytes 14-15: pot / IND_LEVEL span low; both 0 = the noun's full range
    var rangeMax: Int16 = 0       // Bytes 16-17: pot / IND_LEVEL span high
    // Indicator condition timing (caps v8, spec §6.5), carved from the former
    // reserved2 tail: the raw IND_EQUALS/IND_ABOVE condition must hold this
    // long before the LED follows it, like a PLC TON/TOF timer.  0.1 s units,
    // 0 = immediate.  Legal only on the LED types with those two actions;
    // anything else must write 0 or the device rejects the binding.
    var onDelay: UInt16 = 0       // Bytes 18-19
    var offDelay: UInt16 = 0      // Bytes 20-21
    // Byte 22: type-extras flags (caps v18).  CS_AUX_X_* on an aux output
    // slot; every other type must write 0 or the device rejects the binding.
    var extras: UInt8 = 0
    // Byte 23: reserved2 (0)

    /// True when the slot holds a component (not CS_TYPE_NONE).
    var isConfigured: Bool { type != UInt8(CS_TYPE_NONE) }

    /// Serialize to the 24-byte wire layout.  Bytes 22-23 are reserved (0).
    func toData() -> Data {
        var d = Data(count: 24)
        d[0] = type
        d[1] = noun
        d[2] = action
        d[3] = flags
        d[4] = gpio0
        d[5] = gpio1
        d[6] = event
        d[7] = target
        d[8] = index
        d[9] = baseBright
        func put(_ v: Int16, _ off: Int) {
            let u = UInt16(bitPattern: v)
            d[off] = UInt8(u & 0xFF)
            d[off + 1] = UInt8((u >> 8) & 0xFF)
        }
        put(value, 10)
        put(step, 12)
        put(rangeMin, 14)
        put(rangeMax, 16)
        func putU16(_ v: UInt16, _ off: Int) {
            d[off] = UInt8(v & 0xFF)
            d[off + 1] = UInt8((v >> 8) & 0xFF)
        }
        putU16(onDelay, 18)
        putU16(offDelay, 20)
        d[22] = extras
        // 23 reserved2 (0)
        return d
    }

    /// Parse the 24-byte wire layout.  Returns nil if too short.
    static func fromData(_ data: Data) -> CsBinding? {
        guard data.count >= 24 else { return nil }
        let b = data.startIndex
        func i16(_ off: Int) -> Int16 {
            Int16(bitPattern: UInt16(data[b + off]) | (UInt16(data[b + off + 1]) << 8))
        }
        func u16(_ off: Int) -> UInt16 {
            UInt16(data[b + off]) | (UInt16(data[b + off + 1]) << 8)
        }
        return CsBinding(
            type: data[b + 0], noun: data[b + 1], action: data[b + 2], flags: data[b + 3],
            gpio0: data[b + 4], gpio1: data[b + 5],
            event: data[b + 6], target: data[b + 7], index: data[b + 8],
            baseBright: data[b + 9],
            value: i16(10), step: i16(12), rangeMin: i16(14), rangeMax: i16(16),
            onDelay: u16(18), offDelay: u16(20), extras: data[b + 22])
    }
}

/// One entry of the capability type table (4 bytes; spec §2.4).  Says which
/// actions a component can drive, how many GPIOs it consumes, and its pin class.
struct CsTypeDesc: Equatable {
    var actions: UInt16 = 0   // CS_ACT_BIT mask this component can drive
    var pinCount: UInt8 = 0   // GPIOs consumed (1 or 2)
    var pinClass: UInt8 = 0   // CS_PINCLASS_ANY / _ADC
}

/// Capability header returned by CS.CAPS (40 bytes in
/// v3: 4-byte header + 8 CsTypeDesc + a 4-byte tail; spec §2.4).  Hosts build
/// their picker UI from this, not from hardcoded tables, so a future firmware's
/// new types appear with no app change.  The parser reads `typeCount` entries
/// and locates the v3 tail at offset `4 + 4*typeCount`, so it adapts to any
/// type-table size and stays compatible with a shorter v2 header.
struct CsCapsHeader: Equatable {
    var capsVersion: UInt8 = 0
    var maxBindings: UInt8 = 0
    var typeCount: UInt8 = 0
    var nounCount: UInt8 = 0
    var types: [CsTypeDesc] = []
    var maxIrCommands: UInt8 = 0   // v3 tail: IR command sub-slots (0 if pre-v3)
    // v9 tail: the three bytes after max_ir_commands, formerly reserved and so
    // read as zeros on a pre-v9 device - which is exactly "no groups, no
    // macros" and needs no separate version test.
    var maxGroups: UInt8 = 0
    var maxMacros: UInt8 = 0
    var maxMacroSteps: UInt8 = 0

    static func fromData(_ data: Data) -> CsCapsHeader? {
        guard data.count >= 4 else { return nil }
        let b = data.startIndex
        let typeCount = data[b + 2]
        guard data.count >= 4 + Int(typeCount) * 4 else { return nil }
        var types: [CsTypeDesc] = []
        for i in 0..<Int(typeCount) {
            let o = b + 4 + i * 4
            types.append(CsTypeDesc(
                actions: UInt16(data[o]) | (UInt16(data[o + 1]) << 8),
                pinCount: data[o + 2],
                pinClass: data[o + 3]))
        }
        // The v3 tail (max_ir_commands) sits after the variable-length type
        // table; absent on a v2 header, in which case IR is unavailable.  The
        // v9 counts follow it in the same tail, so read each only if present.
        let tailOffset = 4 + Int(typeCount) * 4
        func tailByte(_ i: Int) -> UInt8 {
            let o = tailOffset + i
            return o < data.count ? data[b + o] : 0
        }
        return CsCapsHeader(capsVersion: data[b + 0], maxBindings: data[b + 1],
                            typeCount: typeCount, nounCount: data[b + 3], types: types,
                            maxIrCommands: tailByte(0),
                            maxGroups: tailByte(1), maxMacros: tailByte(2),
                            maxMacroSteps: tailByte(3))
    }
}

/// Per-noun descriptor returned by CS.NOUN_DESC, wValue = noun index
/// (12 bytes in v2; spec §2.5).  Says the noun's kind, enum size, unit-encoded
/// range, unit, target addressing, and the action mask it accepts.  An
/// `actions == 0` noun is unavailable on this platform (e.g. ADAT on RP2040),
/// unless `dflags` carries CS_NDF_DISPLAY (caps v24): then it is a display page only.
struct CsNounDesc: Equatable {
    var kind: UInt8 = 0        // CS_KIND_*
    var enumCount: UInt8 = 0   // valid enum values 0..enumCount-1 (ENUM only)
    var actions: UInt16 = 0    // CS_ACT_BIT mask this noun accepts; 0 = unavailable here
    var minQ8: Int16 = 0       // continuous range low end, unit-encoded (2.1)
    var maxQ8: Int16 = 0       // continuous range high end, unit-encoded
    var unit: UInt8 = 0        // CS_UNIT_*
    var targetKind: UInt8 = 0  // CS_TARGET_*
    var targetCount: UInt8 = 0 // valid target values 0..targetCount-1; 0 when untargeted
    var dflags: UInt8 = 0      // CS_NDF_* (deferred apply)

    /// True when the noun addresses a channel (or channel + band).
    var isTargeted: Bool { targetKind != CS_TARGET_NONE && targetCount > 0 }
    /// True when the noun addresses a filter band (needs an `index` picker too).
    var hasBand: Bool { targetKind == CS_TARGET_DSP_BAND }
    /// A control, indicator or macro step may drive it.  Text never qualifies,
    /// so a kind-3 noun cannot reach the value editors, which assume a number.
    var isBindable: Bool { actions != 0 && kind != CS_KIND_TEXT }
    /// A display page may show it.
    var isDisplayable: Bool { actions != 0 || (dflags & CS_NDF_DISPLAY) != 0 }

    static func fromData(_ data: Data) -> CsNounDesc? {
        guard data.count >= 12 else { return nil }
        let b = data.startIndex
        func i16(_ off: Int) -> Int16 {
            Int16(bitPattern: UInt16(data[b + off]) | (UInt16(data[b + off + 1]) << 8))
        }
        return CsNounDesc(
            kind: data[b + 0], enumCount: data[b + 1],
            actions: UInt16(data[b + 2]) | (UInt16(data[b + 3]) << 8),
            minQ8: i16(4), maxQ8: i16(6),
            unit: data[b + 8], targetKind: data[b + 9],
            targetCount: data[b + 10], dflags: data[b + 11])
    }
}

/// CS.STATUS response (41 bytes in v6; spec §2.6).  `lastStatus`/
/// `lastSlot` report the most recent deferred SET's outcome (`lastSlot` =
/// 0x80|n for an IR sub-slot, 0xFF for save/revert); `dirty` = the live config
/// differs from flash (unsaved preview); `activeMask` (uint16) bit N = binding N
/// is live; `slotStatus[N]` = that slot's per-apply health.  The v3 tail adds
/// the IR component's active mask, learn state, and per-command health; v6
/// widens that tail to 16 sub-slots (spec §11.2).
struct CsStatusPacket: Equatable {
    var lastStatus: UInt8 = 0
    var lastSlot: UInt8 = 0
    var maxBindings: UInt8 = 0
    var dirty: Bool = false        // Byte 3: 1 = unsaved live changes (v3)
    var activeMask: UInt16 = 0     // Bytes 4-5 (LE): bit N = binding N is live
    var slotStatus: [UInt8] = Array(repeating: 0, count: CS_MAX_BINDINGS)   // Bytes 6-21
    var irActiveMask: UInt16 = 0   // Bytes 22-23 (LE): bit N = IR command N is live (v6; uint8 @22 in v3-v5)
    var irLearnState: UInt8 = 0    // Byte 24: CS_IR_LEARN_STATE_* (v6; byte 23 in v3-v5)
    var irCmdStatus: [UInt8] = Array(repeating: 0, count: CS_MAX_IR_COMMANDS)   // Bytes 25-40 (v6; 24-31 in v3-v5)

    /// True when binding `slot` is live (its `activeMask` bit is set).
    func isSlotActive(_ slot: Int) -> Bool {
        slot >= 0 && slot < CS_MAX_BINDINGS && (activeMask & (UInt16(1) << UInt16(slot))) != 0
    }

    /// This slot's per-apply health code (0 = ok / cleared).
    func slotHealth(_ slot: Int) -> UInt8 {
        slot >= 0 && slot < slotStatus.count ? slotStatus[slot] : 0
    }

    /// True when IR command sub-slot `n` is live (valid, learned, receiver up).
    func isIrCmdActive(_ sub: Int) -> Bool {
        sub >= 0 && sub < CS_MAX_IR_COMMANDS && (irActiveMask & (UInt16(1) << UInt16(sub))) != 0
    }

    /// This IR sub-slot's per-apply health code (0 = ok / cleared).
    func irCmdHealth(_ sub: Int) -> UInt8 {
        sub >= 0 && sub < irCmdStatus.count ? irCmdStatus[sub] : 0
    }

    static func fromData(_ data: Data) -> CsStatusPacket? {
        // Three layouts share a prefix: v2 is 22 bytes, v3-v5 add an 8-command
        // IR tail (32 bytes), v6 widens the active mask to uint16 and the
        // command table to 16, pushing learn state to 24 and the statuses to
        // 25 (41 bytes).  Reading a v6 packet at the v3 offsets would take the
        // mask's high byte as the learn state, so the size gate matters.
        guard data.count >= 22 else { return nil }
        let b = data.startIndex
        var slots: [UInt8] = []
        for i in 0..<CS_MAX_BINDINGS { slots.append(data[b + 6 + i]) }
        var irStatus = Array(repeating: UInt8(0), count: CS_MAX_IR_COMMANDS)
        var irActive: UInt16 = 0
        var learn: UInt8 = 0
        if data.count >= 41 {
            irActive = UInt16(data[b + 22]) | (UInt16(data[b + 23]) << 8)
            learn = data[b + 24]
            for i in 0..<CS_MAX_IR_COMMANDS { irStatus[i] = data[b + 25 + i] }
        } else if data.count >= 32 {
            irActive = UInt16(data[b + 22])
            learn = data[b + 23]
            for i in 0..<8 { irStatus[i] = data[b + 24 + i] }
        }
        return CsStatusPacket(
            lastStatus: data[b + 0], lastSlot: data[b + 1], maxBindings: data[b + 2],
            dirty: data[b + 3] != 0,
            activeMask: UInt16(data[b + 4]) | (UInt16(data[b + 5]) << 8), slotStatus: slots,
            irActiveMask: irActive, irLearnState: learn, irCmdStatus: irStatus)
    }
}

/// One learned IR remote-button command (16 bytes; spec §2.7).  Semantically a
/// button-shaped binding: the noun/action/target/value/step fields follow the
/// same CsBinding rules, fired by the learned `code` instead of a GPIO edge.
/// The same bytes appear on the wire (CS.IR_CMD) and in flash.
struct IrCommand: Equatable {
    var noun: UInt8 = 0            // Byte 0: CsNoun
    var action: UInt8 = 0         // Byte 1: CsAction (button subset)
    var flags: UInt8 = 0          // Byte 2: CS_FLAG_WRAP / CS_FLAG_REPEAT only
    var target: UInt8 = 0         // Byte 3: channel address for targeted nouns
    var index: UInt8 = 0          // Byte 4: filter band for CS_TARGET_DSP_BAND
    var proto: UInt8 = 0          // Byte 5: CS_IR_PROTO_*; 0 (NONE) = empty sub-slot
    var value: Int16 = 0          // Bytes 6-7: SET/MOMENTARY target, unit-encoded
    var step: Int16 = 0           // Bytes 8-9: INC/DEC size; 0 = the unit default
    // Bytes 10-11: reserved (0)
    var code: UInt32 = 0          // Bytes 12-15 (LE): the learned code; 0 = never learned

    /// True when the sub-slot holds a learned command (not CS_IR_PROTO_NONE).
    var isConfigured: Bool { proto != CS_IR_PROTO_NONE }

    /// Serialize to the 16-byte wire layout.  Bytes 10-11 are reserved (0).
    func toData() -> Data {
        var d = Data(count: 16)
        d[0] = noun
        d[1] = action
        d[2] = flags
        d[3] = target
        d[4] = index
        d[5] = proto
        func put16(_ v: Int16, _ off: Int) {
            let u = UInt16(bitPattern: v)
            d[off] = UInt8(u & 0xFF); d[off + 1] = UInt8((u >> 8) & 0xFF)
        }
        put16(value, 6)
        put16(step, 8)
        // 10-11 reserved (0)
        for i in 0..<4 { d[12 + i] = UInt8((code >> (8 * UInt32(i))) & 0xFF) }
        return d
    }

    /// Parse the 16-byte wire layout.  Returns nil if too short.
    static func fromData(_ data: Data) -> IrCommand? {
        guard data.count >= 16 else { return nil }
        let b = data.startIndex
        func i16(_ off: Int) -> Int16 {
            Int16(bitPattern: UInt16(data[b + off]) | (UInt16(data[b + off + 1]) << 8))
        }
        let code = (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[b + 12 + $1]) << (8 * UInt32($1))) }
        return IrCommand(
            noun: data[b + 0], action: data[b + 1], flags: data[b + 2],
            target: data[b + 3], index: data[b + 4], proto: data[b + 5],
            value: i16(6), step: i16(8), code: code)
    }
}

/// Outcome of arming an IR learn.
enum CsIrLearnArmResult: Equatable {
    case armed
    /// The device STALLed: no live IR receiver.
    case noReceiver
    /// Another DSPi Link session holds the device lock; nothing was sent.
    case locked
}

/// A thread-safe flag that exactly one caller can clear, so racing release
/// paths release once.
final class HeldFlag {
    private var value = false
    private let lock = NSLock()
    var held: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
    /// Clears the flag; true only for the caller that found it set.
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let was = value
        value = false
        return was
    }
}

/// Result of CS.IR_LEARN_STATUS (8 bytes; spec §3.6.1):
/// {state, protocol, 0, 0, code_le32}.  `state` is CS_IR_LEARN_STATE_DONE (2)
/// with protocol/code valid, or _TIMEOUT (3) / _ARMED (1) / _IDLE (0).
struct CsIrLearnResult: Equatable {
    var state: UInt8 = 0
    var proto: UInt8 = 0
    var code: UInt32 = 0

    var isDone: Bool { state == CS_IR_LEARN_STATE_DONE }
    var isTimeout: Bool { state == CS_IR_LEARN_STATE_TIMEOUT }

    static func fromData(_ data: Data) -> CsIrLearnResult? {
        guard data.count >= 8 else { return nil }
        let b = data.startIndex
        let code = (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[b + 4 + $1]) << (8 * UInt32($1))) }
        return CsIrLearnResult(state: data[b + 0], proto: data[b + 1], code: code)
    }
}

// MARK: - Control Surfaces: target groups and macros (caps v9)
//
// Wire-format structs mirroring firmware `control_surfaces.h`
// (control_surfaces_groups_macros_spec.md §2).  A group names a set of
// channels a single control addresses as a unit; a macro is a short sequence
// of parameter changes a button-shaped event fires.  Both are device-global,
// live in the preset directory beside the bindings, and are covered by the
// same Apply / Save / Revert preview model.

/// Reads a fixed-width NUL-terminated name field, the 32-byte convention
/// shared by preset, channel, control-surface slot, group and macro names.
private func csReadName(_ data: Data, at offset: Int, length: Int = CS_NAME_LEN) -> String {
    let b = data.startIndex + offset
    guard b + length <= data.endIndex else { return "" }
    return String(decoding: data[b..<(b + length)].prefix { $0 != 0 }, as: UTF8.self)
}

/// Writes a name into a fixed-width NUL-padded field.  Truncates to
/// `length - 1` bytes so the terminator always survives, exactly as the
/// firmware does on its side.
private func csWriteName(_ name: String, into d: inout Data, at offset: Int, length: Int = CS_NAME_LEN) {
    for (i, byte) in name.utf8.prefix(length - 1).enumerated() { d[offset + i] = byte }
}

/// One target group (36 bytes, caps v27): a named set of channels in combined
/// DSP numbering (inputs first, then outputs).  Each control acts on the members
/// its noun can address (see `CsGroupResolver`).  All-zero is an empty slot.
struct CsGroup: Equatable {
    var memberMask: UInt32 = 0    // Bytes 0-3: bit N = DSP channel N
    var name: String = ""         // Bytes 4-35: NUL-terminated

    /// True when the slot holds a group the device will store (any member).
    var isConfigured: Bool { memberMask != 0 }
    /// Member DSP channels, ascending.
    var members: [Int] { (0..<32).filter { memberMask & (UInt32(1) << UInt32($0)) != 0 } }
    var memberCount: Int { memberMask.nonzeroBitCount }

    static let wireLength = 36
    /// The caps v9-v26 record: a kind byte, 3 reserved, the mask, then the name.
    static let legacyWireLength = 40

    func toData() -> Data {
        var d = Data(count: CsGroup.wireLength)
        for i in 0..<4 { d[i] = UInt8((memberMask >> (8 * UInt32(i))) & 0xFF) }
        csWriteName(name, into: &d, at: 4)
        return d
    }

    static func fromData(_ data: Data) -> CsGroup? {
        guard data.count >= wireLength else { return nil }
        let b = data.startIndex
        let mask = (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[b + $1]) << (8 * UInt32($1))) }
        return CsGroup(memberMask: mask, name: csReadName(data, at: 4))
    }

    /// Converts a pre-v27 typed record, the way the firmware migrates flash:
    /// input and all-channel masks carry over, output masks move up past the
    /// inputs, and any other kind becomes an empty slot.
    static func fromLegacyData(_ data: Data, inputCount: Int) -> CsGroup? {
        guard data.count >= legacyWireLength else { return nil }
        let b = data.startIndex
        let mask = (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[b + 4 + $1]) << (8 * UInt32($1))) }
        guard data[b + 1] == 0, data[b + 2] == 0, data[b + 3] == 0 else { return CsGroup() }
        let converted: UInt32
        switch data[b] {
        case CS_TARGET_DSP_CH: converted = mask
        case CS_TARGET_INPUT_CH:
            // Bits past the inputs would alias outputs; the old record was invalid anyway.
            converted = inputCount < 32 && mask >> UInt32(inputCount) != 0 ? 0 : mask
        case CS_TARGET_OUTPUT_CH:
            guard inputCount > 0, inputCount < 32 else { converted = inputCount == 0 ? mask : 0; break }
            converted = mask >> UInt32(32 - inputCount) != 0 ? 0 : mask << UInt32(inputCount)
        default: return CsGroup()
        }
        guard converted != 0 else { return CsGroup() }
        return CsGroup(memberMask: converted, name: csReadName(data, at: 8))
    }

    /// A stored record of either generation, told apart by its length.
    static func decodeStored(_ data: Data, inputCount: Int) -> CsGroup? {
        data.count >= legacyWireLength ? fromLegacyData(data, inputCount: inputCount) : fromData(data)
    }
}

/// Which members of a group a given noun acts on, mirroring the firmware's
/// per-noun resolution.  Results are DSP channel numbers.
struct CsGroupResolver {
    var inputCount: Int
    var outputCount: Int

    /// PEQ bands 0-9 on every channel; crossover bands 20-23 only on outputs,
    /// and only for filter frequency and bypass.  Same rule as a single target.
    func bandValid(noun: Int, band: Int, dspChannel ch: Int) -> Bool {
        if band >= 0 && band < 10 { return true }
        let xover = band >= 20 && band < 20 + WIRE_MAX_XOVER_BANDS && ch >= inputCount
        return xover && (noun == CS_NOUN_FILTER_FREQ || noun == CS_NOUN_FILTER_BYPASS)
    }

    func bands(noun: Int, dspChannel ch: Int) -> [Int] {
        (Array(0..<10) + Array(20..<(20 + WIRE_MAX_XOVER_BANDS)))
            .filter { bandValid(noun: noun, band: $0, dspChannel: ch) }
    }

    /// `band` nil on a band noun means "any band", which is what a group picker
    /// asks before the band is chosen.  Empty means the device would refuse it.
    func applicableMembers(mask: UInt32, nd: CsNounDesc, noun: Int, band: Int?) -> [Int] {
        func limited(_ m: UInt32, _ count: Int) -> [Int] {
            (0..<min(count, 32)).filter { m & (UInt32(1) << UInt32($0)) != 0 }
        }
        let count = Int(nd.targetCount)
        switch nd.targetKind {
        case CS_TARGET_INPUT_CH:
            return limited(mask, min(count, inputCount))
        case CS_TARGET_OUTPUT_CH:
            guard inputCount < 32 else { return [] }
            return limited(mask >> UInt32(inputCount), count).map { $0 + inputCount }
        case CS_TARGET_DSP_CH:
            return limited(mask, count)
        case CS_TARGET_DSP_BAND:
            return limited(mask, count).filter { ch in
                band.map { bandValid(noun: noun, band: $0, dspChannel: ch) }
                    ?? !bands(noun: noun, dspChannel: ch).isEmpty
            }
        default:
            return []   // aux and untargeted nouns never take a group
        }
    }

    /// Bands a grouped band noun can offer: any band valid on at least one
    /// applicable member, since the firmware skips members a band does not fit.
    func bandUnion(mask: UInt32, nd: CsNounDesc, noun: Int) -> [Int] {
        let members = applicableMembers(mask: mask, nd: nd, noun: noun, band: nil)
        return Set(members.flatMap { bands(noun: noun, dspChannel: $0) }).sorted()
    }

    /// "Affects Out 1, Out 2. Inputs skipped." for the line under a group picker.
    func affectsText(mask: UInt32, nd: CsNounDesc, noun: Int, band: Int?,
                     name: (Int) -> String) -> String {
        let all = (0..<32).filter { mask & (UInt32(1) << UInt32($0)) != 0 }
        let applied = applicableMembers(mask: mask, nd: nd, noun: noun, band: band)
        guard !applied.isEmpty else { return "No channel in this group fits this control." }
        let skipped = all.filter { !applied.contains($0) }
        var text = "Affects " + applied.map(name).joined(separator: ", ") + "."
        guard !skipped.isEmpty else { return text }
        let groupInputs = all.filter { $0 < inputCount }
        let groupOutputs = all.filter { $0 >= inputCount }
        if skipped == groupInputs {
            text += " Inputs skipped."
        } else if skipped == groupOutputs {
            text += " Outputs skipped."
        } else {
            text += " Skips " + skipped.map(name).joined(separator: ", ") + "."
        }
        return text
    }
}

/// One macro step (12 bytes; groups+macros spec §2.3): a stripped button-shaped
/// binding the sequencer fires after `preDelay`.  Actions are the SET / TOGGLE /
/// INC / DEC / TRIGGER subset and the only legal flags are WRAP and GROUP - a
/// step has no pin, no gesture and nothing to hold, so the rest are meaningless.
/// An all-zero record is an empty step, skipped at execution.
struct CsMacroStep: Equatable {
    var noun: UInt8 = 0        // Byte 0: CsNoun; never CS_NOUN_MACRO (no nesting)
    var action: UInt8 = 0      // Byte 1: CsAction (step subset)
    var flags: UInt8 = 0       // Byte 2: CS_FLAG_WRAP | CS_FLAG_GROUP
    var target: UInt8 = 0      // Byte 3: channel, or group index when GROUP is set
    var index: UInt8 = 0       // Byte 4: filter band for CS_TARGET_DSP_BAND nouns
    // Byte 5: reserved (0)
    var value: Int16 = 0       // Bytes 6-7: as CsBinding.value
    var step: Int16 = 0        // Bytes 8-9: INC/DEC size; 0 = the unit default
    var preDelay: UInt16 = 0   // Bytes 10-11: wait before this step runs, 10 ms units

    /// True when the step does something (an all-zero record is a skipped hole).
    var isConfigured: Bool { self != CsMacroStep() }
    /// True when `target` addresses a group rather than a channel.
    var isGrouped: Bool { flags & CS_FLAG_GROUP != 0 }

    func toData() -> Data {
        var d = Data(count: 12)
        d[0] = noun; d[1] = action; d[2] = flags; d[3] = target; d[4] = index
        // 5 reserved (0)
        func put16(_ v: Int16, _ off: Int) {
            let u = UInt16(bitPattern: v)
            d[off] = UInt8(u & 0xFF); d[off + 1] = UInt8((u >> 8) & 0xFF)
        }
        put16(value, 6)
        put16(step, 8)
        d[10] = UInt8(preDelay & 0xFF); d[11] = UInt8((preDelay >> 8) & 0xFF)
        return d
    }

    static func fromData(_ data: Data) -> CsMacroStep? {
        guard data.count >= 12 else { return nil }
        let b = data.startIndex
        func i16(_ off: Int) -> Int16 {
            Int16(bitPattern: UInt16(data[b + off]) | (UInt16(data[b + off + 1]) << 8))
        }
        return CsMacroStep(
            noun: data[b + 0], action: data[b + 1], flags: data[b + 2],
            target: data[b + 3], index: data[b + 4],
            value: i16(6), step: i16(8),
            preDelay: UInt16(data[b + 10]) | (UInt16(data[b + 11]) << 8))
    }
}

/// One macro (132 bytes read back whole via CS.MACRO; spec §2.4).  It
/// is written in pieces: a 36-byte header carrying the name and step count,
/// plus one SET per step, because the whole record exceeds the 64-byte vendor
/// SET buffer.  Only `steps[0..<stepCount]` execute.
struct CsMacro: Equatable {
    var name: String = ""
    var stepCount: UInt8 = 0
    var steps: [CsMacroStep] = Array(repeating: CsMacroStep(), count: CS_MAX_MACRO_STEPS)

    /// True when the macro would do something if fired.
    var isConfigured: Bool { stepCount > 0 || !name.isEmpty }
    /// The steps that actually execute, in order.
    var activeSteps: ArraySlice<CsMacroStep> { steps.prefix(Int(stepCount)) }

    /// The 36-byte CS.MACRO_HEADER payload (name + step count only).
    func headerData() -> Data {
        var d = Data(count: 36)
        csWriteName(name, into: &d, at: 0)
        d[32] = stepCount
        // 33-35 reserved (0)
        return d
    }

    /// Parse the 132-byte CS.MACRO response.
    static func fromData(_ data: Data) -> CsMacro? {
        guard data.count >= 132 else { return nil }
        let b = data.startIndex
        var steps: [CsMacroStep] = []
        for i in 0..<CS_MAX_MACRO_STEPS {
            let o = b + 36 + i * 12
            steps.append(CsMacroStep.fromData(data[o..<(o + 12)]) ?? CsMacroStep())
        }
        // Clamp the count to the steps that actually exist.  The UI iterates
        // 0..<stepCount over a fixed 8-element array, so an implausible value
        // from a corrupt record would be an out-of-bounds crash rather than a
        // display glitch.  The firmware sanitizes its own copy on load; this
        // makes the host independent of that.
        return CsMacro(name: csReadName(data, at: 0),
                       stepCount: min(data[b + 32], UInt8(CS_MAX_MACRO_STEPS)),
                       steps: steps)
    }
}

/// CS.EXT_STATUS response (24 bytes; spec §2.6).  Carries the device's
/// group and macro limits again (the caps header has them too), what the
/// sequencer is doing right now, and the stored-record validity of every group
/// and macro - the group/macro counterpart of `CsStatusPacket.slotStatus`.
struct CsExtStatusPacket: Equatable {
    var maxGroups: UInt8 = 0
    var maxMacros: UInt8 = 0
    var maxMacroSteps: UInt8 = 0
    var macroRunning: UInt8 = CS_MACRO_NONE   // running macro index; 0xFF = idle
    var macroStep: UInt8 = 0                  // current step index while running
    var groupStatus: [UInt8] = Array(repeating: 0, count: CS_MAX_GROUPS)
    var macroStatus: [UInt8] = Array(repeating: 0, count: CS_MAX_MACROS)

    /// True while the sequencer is running a macro.
    var isRunning: Bool { macroRunning != CS_MACRO_NONE }

    static func fromData(_ data: Data) -> CsExtStatusPacket? {
        guard data.count >= 24 else { return nil }
        let b = data.startIndex
        return CsExtStatusPacket(
            maxGroups: data[b + 0], maxMacros: data[b + 1], maxMacroSteps: data[b + 2],
            macroRunning: data[b + 3], macroStep: data[b + 4],
            groupStatus: (0..<CS_MAX_GROUPS).map { data[b + 8 + $0] },
            macroStatus: (0..<CS_MAX_MACROS).map { data[b + 16 + $0] })
    }
}

// MARK: - Control Surfaces: I2C display (caps v10)
//
// Wire-format structs mirroring firmware `control_surfaces.h`
// (control_surfaces_display_spec.md §2).  The display is a container binding
// like the IR receiver - SDA, SCL, a model and an address - and everything it
// shows is configured separately: a config record and a table of pages, each
// page being a {noun, target} drawn from the same noun table the bindings use.

/// Display configuration (12 bytes; display spec §2.2).  Timing fields are in
/// 0.1 s units, like the indicator delays.
struct CsDisplayCfg: Equatable {
    var mode: UInt8 = 0            // Byte 0: CS_DMODE_*
    var homePage: UInt8 = 0        // Byte 1: page shown in FIXED mode
    var dwell: UInt16 = 30         // Bytes 2-3: rotation period, 0.1 s units
    var overlayHold: UInt16 = 20   // Bytes 4-5: pop-up hold, 0.1 s; 0 = no pop-up
    var brightness: UInt8 = 0      // Byte 6: 0 = the driver default
    var flags: UInt8 = 0           // Byte 7: CS_DCFG_*
    var editTimeout: UInt16 = 100  // Bytes 8-9: edit auto-disarm, 0.1 s; 0 = manual
    /// Byte 10 (caps v24): text page scroll time per column, 10 ms units; 0 = the
    /// 350 ms default.  Kept as read so a rewrite never wipes another host's value.
    var scrollStep: UInt8 = 0
    // Byte 11: reserved (0)

    /// Horizontal alignment of the label line (caps v11; display spec §5.1),
    /// one of the two 2-bit CS_DALIGN_* fields inside `flags`.
    var labelAlign: UInt8 {
        get { (flags & CS_DCFG_LABEL_ALIGN) >> CS_DCFG_LABEL_ALIGN_SHIFT }
        set {
            flags = (flags & ~CS_DCFG_LABEL_ALIGN)
                | ((newValue << CS_DCFG_LABEL_ALIGN_SHIFT) & CS_DCFG_LABEL_ALIGN)
        }
    }

    /// Horizontal alignment of the value line.  Centre keeps the value on the
    /// same columns armed and unarmed, since the edit markers claim the outer
    /// column of each side either way.
    var valueAlign: UInt8 {
        get { (flags & CS_DCFG_VALUE_ALIGN) >> CS_DCFG_VALUE_ALIGN_SHIFT }
        set {
            flags = (flags & ~CS_DCFG_VALUE_ALIGN)
                | ((newValue << CS_DCFG_VALUE_ALIGN_SHIFT) & CS_DCFG_VALUE_ALIGN)
        }
    }

    func toData() -> Data {
        var d = Data(count: 12)
        d[0] = mode; d[1] = homePage
        func put(_ v: UInt16, _ off: Int) {
            d[off] = UInt8(v & 0xFF); d[off + 1] = UInt8((v >> 8) & 0xFF)
        }
        put(dwell, 2)
        put(overlayHold, 4)
        d[6] = brightness; d[7] = flags
        put(editTimeout, 8)
        d[10] = scrollStep
        return d
    }

    /// Parses the config from `data` at `offset` - the GET response carries a
    /// 4-byte limits header before it, while flash and the SET payload do not.
    static func fromData(_ data: Data, offset: Int = 0) -> CsDisplayCfg? {
        let b = data.startIndex + offset
        guard data.endIndex - b >= 12 else { return nil }
        func u16(_ o: Int) -> UInt16 { UInt16(data[b + o]) | (UInt16(data[b + o + 1]) << 8) }
        return CsDisplayCfg(mode: data[b], homePage: data[b + 1],
                            dwell: u16(2), overlayHold: u16(4),
                            brightness: data[b + 6], flags: data[b + 7],
                            editTimeout: u16(8), scrollStep: data[b + 10])
    }

    /// Choices for `scrollStep`, in 10 ms units.  The firmware takes 0 or 10..250.
    static let scrollStepChoices: [UInt8] = [0, 10, 15, 20, 25, 30, 40, 50, 75, 100, 150, 200, 250]

    /// "Default (350 ms)", "150 ms", "1.5 s": the time each column of scrolling text holds.
    static func scrollStepLabel(_ step: UInt8) -> String {
        if step == 0 { return "Default (\(CS_DISPLAY_SCROLL_DEFAULT_MS) ms)" }
        let ms = Int(step) * 10
        if ms < 1000 { return "\(ms) ms" }
        let s = Double(ms) / 1000
        return s == s.rounded() ? String(format: "%.0f s", s) : String(format: "%.2g s", s)
    }
}

/// One display page (4 bytes; display spec §2.3): what to show and for which
/// channel or group.  An all-zero record is an empty slot.
struct CsDisplayPage: Equatable {
    var noun: UInt8 = 0     // Byte 0: CsNoun to show
    var target: UInt8 = 0   // Byte 1: channel, or group index when GROUP is set
    var index: UInt8 = 0    // Byte 2: filter band for CS_TARGET_DSP_BAND nouns
    var flags: UInt8 = 0    // Byte 3: CS_DPAGE_*

    /// True when the slot is in use.  ACTIVE is the firmware's own marker; an
    /// inactive record must be all-zero.
    var isActive: Bool { flags & CS_DPAGE_ACTIVE != 0 }
    var isGrouped: Bool { flags & CS_DPAGE_GROUP != 0 }
    var isLarge: Bool { flags & CS_DPAGE_LARGE != 0 }
    var hasBar: Bool { flags & CS_DPAGE_BAR != 0 }

    func toData() -> Data { Data([noun, target, index, flags]) }

    static func fromData(_ data: Data) -> CsDisplayPage? {
        guard data.count >= 4 else { return nil }
        let b = data.startIndex
        return CsDisplayPage(noun: data[b], target: data[b + 1],
                             index: data[b + 2], flags: data[b + 3])
    }
}

/// Live display state (8 bytes; display spec §2.4).  `nakCount` is a
/// saturating count of I2C aborts, which is how a miswired or absent module
/// announces itself: the driver keeps retrying and the count climbs.
struct CsDisplayStatus: Equatable {
    var initState: UInt8 = 0
    var currentPage: UInt8 = CS_DISPLAY_PAGE_NONE
    var flags: UInt8 = 0
    var model: UInt8 = 0
    var nakCount: UInt16 = 0

    var isLive: Bool { initState == CS_DISP_STATE_LIVE }
    var overlayShowing: Bool { flags & CS_DISP_FLAG_OVERLAY != 0 }
    var editArmed: Bool { flags & CS_DISP_FLAG_EDIT != 0 }

    static func fromData(_ data: Data) -> CsDisplayStatus? {
        guard data.count >= 8 else { return nil }
        let b = data.startIndex
        return CsDisplayStatus(initState: data[b], currentPage: data[b + 1],
                               flags: data[b + 2], model: data[b + 3],
                               nakCount: UInt16(data[b + 4]) | (UInt16(data[b + 5]) << 8))
    }
}

// MARK: - Signal Generator Wire Structs
//
// Wire-format structs mirroring firmware `siggen.h`
// (test_signals_spec.md §3).  All packed, little-endian; floats are IEEE-754
// single precision.  The generator is transient: never persisted to flash,
// stopped by preset load and factory reset.

/// The 36-byte generator configuration - payload of MEAS.SIGGEN_CONFIG and
/// response of MEAS.SIGGEN_CONFIG (spec §3.1).  p1..p4 are per-type
/// parameters (spec §2); duration/repeat/gap depend on the timing model
/// (spec §6).
struct SiggenConfig: Equatable {
    var version: UInt8 = SIGGEN_CFG_VERSION
    var signalType: UInt8 = 0          // SiggenType 0..14
    var channelMask: UInt16 = 0        // bit i = output i; clamped to valid outputs
    var invertMask: UInt16 = 0         // polarity-inverted subset of channelMask
    var flags: UInt8 = 0               // SIGGEN_FLAG_* bitmask
    var levelDB: Float = -20.0         // peak level dBFS, -120..0
    var durationMS: UInt32 = 0         // timing-model dependent
    var repeatCount: UInt16 = 0        // timing-model dependent (0 = infinite)
    var gapMS: UInt16 = 0              // inter-cycle silence
    var p1: Float = 0
    var p2: Float = 0
    var p3: Float = 0
    var p4: Float = 0

    /// Serialize to the 36-byte wire layout.  Byte 7 is reserved (0).
    func toData() -> Data {
        var d = Data(count: 36)
        d[0] = version
        d[1] = signalType
        func putU16(_ v: UInt16, _ off: Int) {
            d[off] = UInt8(v & 0xFF)
            d[off + 1] = UInt8((v >> 8) & 0xFF)
        }
        func putU32(_ v: UInt32, _ off: Int) {
            for i in 0..<4 { d[off + i] = UInt8((v >> (8 * i)) & 0xFF) }
        }
        func putF32(_ v: Float, _ off: Int) { putU32(v.bitPattern, off) }
        putU16(channelMask, 2)
        putU16(invertMask, 4)
        d[6] = flags
        // 7 reserved (0)
        putF32(levelDB, 8)
        putU32(durationMS, 12)
        putU16(repeatCount, 16)
        putU16(gapMS, 18)
        putF32(p1, 20)
        putF32(p2, 24)
        putF32(p3, 28)
        putF32(p4, 32)
        return d
    }

    /// Parse the 36-byte wire layout.  Returns nil if too short.
    static func fromData(_ data: Data) -> SiggenConfig? {
        guard data.count >= 36 else { return nil }
        let b = data.startIndex
        func u16(_ off: Int) -> UInt16 {
            UInt16(data[b + off]) | (UInt16(data[b + off + 1]) << 8)
        }
        func u32(_ off: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[b + off + $1]) << (8 * $1)) }
        }
        func f32(_ off: Int) -> Float { Float(bitPattern: u32(off)) }
        return SiggenConfig(
            version: data[b + 0], signalType: data[b + 1],
            channelMask: u16(2), invertMask: u16(4), flags: data[b + 6],
            levelDB: f32(8), durationMS: u32(12),
            repeatCount: u16(16), gapMS: u16(18),
            p1: f32(20), p2: f32(24), p3: f32(28), p4: f32(32))
    }
}

/// MEAS.SIGGEN_STATUS response (16 bytes; spec §3.2).  `state` already
/// folds in the fade overlay (FADE_IN / FADE_OUT).
struct SiggenStatus: Equatable {
    var version: UInt8 = SIGGEN_CFG_VERSION
    var state: UInt8 = SIGGEN_STATE_IDLE
    var signalType: UInt8 = 0          // active or last SiggenType
    var activeChannel: UInt8 = 0xFF    // walk channel; 0xFF when not walking
    var elapsedMS: UInt32 = 0
    var cyclesDone: UInt16 = 0
    var stopReason: UInt8 = SIGGEN_STOP_NONE
    var currentFreq: Float = 0         // instantaneous sweep Hz; 0 when not sweeping

    var isRunning: Bool { state != SIGGEN_STATE_IDLE }

    static func fromData(_ data: Data) -> SiggenStatus? {
        guard data.count >= 16 else { return nil }
        let b = data.startIndex
        func u32(_ off: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[b + off + $1]) << (8 * $1)) }
        }
        return SiggenStatus(
            version: data[b + 0], state: data[b + 1],
            signalType: data[b + 2], activeChannel: data[b + 3],
            elapsedMS: u32(4),
            cyclesDone: UInt16(data[b + 8]) | (UInt16(data[b + 9]) << 8),
            stopReason: data[b + 10],
            currentFreq: Float(bitPattern: u32(12)))
    }
}

/// Caps header returned by MEAS.SIGGEN_CAPS (8 bytes;
/// spec §3.3).  `multitoneMax` and `outputChannels` are the two
/// platform-dependent fields (RP2040: 5/8, RP2350: 9/16).
struct SiggenCapsHeader: Equatable {
    var version: UInt8 = 0
    var typeCount: UInt8 = 0
    var outputChannels: UInt8 = 0
    var multitoneMax: UInt8 = 0
    var validChannelMask: UInt16 = 0

    static func fromData(_ data: Data) -> SiggenCapsHeader? {
        guard data.count >= 8 else { return nil }
        let b = data.startIndex
        return SiggenCapsHeader(
            version: data[b + 0], typeCount: data[b + 1],
            outputChannels: data[b + 2], multitoneMax: data[b + 3],
            validChannelMask: UInt16(data[b + 4]) | (UInt16(data[b + 5]) << 8))
    }
}

/// One of the four per-parameter descriptors inside a SiggenTypeDesc
/// (13 bytes each; spec §3.4).  Floats are unaligned on the wire.
struct SiggenParamDesc: Equatable {
    var semantic: UInt8 = SIGGEN_PARAM_UNUSED
    var min: Float = 0
    var max: Float = 0
    var def: Float = 0

    var isUsed: Bool { semantic != SIGGEN_PARAM_UNUSED }
}

/// Per-type descriptor returned by MEAS.SIGGEN_TYPE_DESC with wValue = type
/// index (62 bytes; spec §3.4).  The authoritative source for parameter
/// ranges and defaults - already reflects the running platform's
/// multitone_max.
struct SiggenTypeDesc: Equatable {
    var id: UInt8 = 0
    var name: String = ""              // NUL-padded 8-char short name on the wire
    var timingModel: UInt8 = SIGGEN_TIMING_CONTINUOUS
    var params: [SiggenParamDesc] = Array(repeating: SiggenParamDesc(), count: 4)

    static func fromData(_ data: Data) -> SiggenTypeDesc? {
        guard data.count >= 62 else { return nil }
        let b = data.startIndex
        func f32(_ off: Int) -> Float {
            Float(bitPattern: (0..<4).reduce(UInt32(0)) {
                $0 | (UInt32(data[b + off + $1]) << (8 * $1))
            })
        }
        let nameBytes = data[(b + 1)..<(b + 9)].prefix { $0 != 0 }
        var params: [SiggenParamDesc] = []
        for i in 0..<4 {
            let o = 10 + i * 13
            params.append(SiggenParamDesc(
                semantic: data[b + o],
                min: f32(o + 1), max: f32(o + 5), def: f32(o + 9)))
        }
        return SiggenTypeDesc(
            id: data[b + 0],
            name: String(decoding: nameBytes, as: UTF8.self),
            timingModel: data[b + 9],
            params: params)
    }
}

// MARK: - Platform Info

/// Lightweight observable holding just the connected device's platform name.
/// `DSPViewModel` republishes ~16x/second (peak/CPU meters via fetchStatus), so
/// any SwiftUI Scene that observed it merely to read `platformName` rebuilt its
/// entire `.commands` menu tree on every tick - which tore down and reopened any
/// open submenu (the "Favorite Profiles" open/close flicker). `platformName`
/// changes only on connect, so the menu bar observes this mirror instead.
final class PlatformInfo: ObservableObject {
    static let shared = PlatformInfo()
    @Published var name: String = ""
    private init() {}
}

// MARK: - View Model

class DSPViewModel: ObservableObject {
    /// Per-input preamp (dB).  Always `MAX_MATRIX_INPUTS` (8) wide: indices 0/1
    /// are the stereo USB L/R bus (also the master chain), 2-7 are the extra
    /// USB channels in RP2350 8-channel input mode.  Indices 2-7 stay 0 on
    /// stereo-only firmware.
    @Published var preampDB: [Float] = Array(repeating: 0.0, count: MAX_MATRIX_INPUTS)

    /// Stereo input pair links, one bit per adjacent pair: bit p couples input
    /// channels 2p and 2p+1.  A linked pair mirrors preamp and PEQ edits across
    /// both halves and draws both curves together - what Link L/R has always
    /// done for inputs 1/2 (pair 0, the only one on by default), now available
    /// on 3/4, 5/6 and 7/8 too.  Persisted per device serial.
    @Published var linkedInputPairs: UInt8 = DSPViewModel.defaultLinkedInputPairs {
        didSet {
            guard linkedInputPairs != oldValue, !isRestoringInputPairLinks else { return }
            Self.storeLinkedInputPairs(linkedInputPairs, serial: selectedDevice?.serial)
        }
    }
    /// Set while a stored mask is being applied so the restore doesn't write
    /// straight back out under the newly selected device's key.
    private var isRestoringInputPairLinks = false
    @Published var masterVolumeDB: Float = 0.0
    /// Vendor-channel "user volume" — same field as the UAC1 host slider
    /// (`audio_state.volume`), driven via ROUTE.USER_VOLUME.
    /// Used as the sidebar volume control when input source is non-USB.
    /// Range: -60.0 ... 0.0 dB.
    @Published var userVolumeDB: Float = 0.0
    @Published var bypass: Bool = false
    @Published var channelData: [Int: [FilterParams]] = [:]
    /// Crossover bands per EQ channel.  Only output channels (eqCh >= chOut1) carry
    /// real entries; master channels are kept empty since crossover is
    /// rejected pre-matrix-mixer per spec §1.  Always 4 bands per channel
    /// (the 16-byte WireBandParams entries mapped to wire band indices 20..23).
    @Published var xoverData: [Int: [FilterParams]] = [:]
    @Published var channelVisibility: [Int: Bool] = [:]
    @Published var channelDelays: [Int: Float] = [:]
    // Only the master switches live here, because the main window's toggle
    // pills read them and they change on a click rather than during a gesture.
    // Every sweepable parameter is in the module object; see ToolParameters.swift.
    @Published var loudnessEnabled: Bool = false
    /// The board answers DYN.LOUDNESS_TREBLE (firmware from 2026-12-16).
    @Published var loudnessTrebleSupported = false
    let loudness = LoudnessParameters()
    @Published var crossfeedEnabled: Bool = false
    let crossfeed = CrossfeedParameters()

    // Psychoacoustic Bass (V23): parameters in `psybass`, master switch here.
    @Published var psybassEnabled: Bool = false
    let psybass = PsybassParameters()

    // Subharmonic Synthesizer (V29, extended V30): parameters and live
    // telemetry in `subharm`, master switch here.
    @Published var subharmEnabled: Bool = false
    let subharm = SubharmParameters()

    // Tube Modeller (V31): valve-style waveshaper with supply sag and an optional
    // output stage, per output channel selected by `tube.outputMask`.  Only the
    // master switch lives here, because the main window's toggle pills read it;
    // every sweepable parameter is in `tube` so a drag does not invalidate the
    // whole app.  See ToolParameters.swift.
    @Published var tubeEnabled: Bool = false
    let tube = TubeParameters()

    // Output Limiter (V32): per-output enable, threshold, release and link
    // group, plus the polled engage state and meter.  No master switch, so
    // nothing lives on the view model itself.
    let limiter = LimiterParameters()

    // Stereo Upmixer v2 (V35): two profiles, each a source pair split into
    // seven generated channels that the module routes to outputs itself.  Every
    // field, enables included, lives in `upmix`; defaults match the firmware's.
    let upmix = UpmixParameters()

    // Stereo Spatializer (V36): width / crosstalk cancellation on output pairs.
    @Published var spatialEnabled: Bool = false
    let spatial = SpatialParameters()

    // Matrix mixer state (up to 8 inputs x 8 outputs).  Backing arrays are
    // always MAX_MATRIX_INPUTS rows so crosspoint bindings for inputs 2-7 are
    // always valid; the UI renders only `numMatrixInputs` of them.  Rows 2-7
    // stay all-false / 0 dB on stereo-only firmware.
    @Published var matrixRouting = Array(repeating: Array(repeating: false, count: WIRE_MAX_OUTPUT_CHANNELS), count: MAX_MATRIX_INPUTS)
    @Published var matrixGain = Array(repeating: Array(repeating: Float(0.0), count: WIRE_MAX_OUTPUT_CHANNELS), count: MAX_MATRIX_INPUTS)
    @Published var matrixInvert = Array(repeating: Array(repeating: false, count: WIRE_MAX_OUTPUT_CHANNELS), count: MAX_MATRIX_INPUTS)
    @Published var outputEnabled = Array(repeating: false, count: WIRE_MAX_OUTPUT_CHANNELS)
    @Published var outputGainDB = Array(repeating: Float(0.0), count: WIRE_MAX_OUTPUT_CHANNELS)
    @Published var outputMuted = Array(repeating: false, count: WIRE_MAX_OUTPUT_CHANNELS)
    @Published var outputDelayMS = Array(repeating: Float(0.0), count: WIRE_MAX_OUTPUT_CHANNELS)
    @Published var channelNames: [String] = DSPViewModel.defaultChannelNames(for: "")
    /// By output slot: the data pin (a PWM slot's left pin), the PWM right pin
    /// and the PWM quality level.  Right pins and levels are kept for every type.
    @Published var outputPins: [UInt8] = OUTPUT_PIN_DEFAULTS
    @Published var outputPinsR: [UInt8] = OUTPUT_PIN_R_DEFAULTS
    @Published var pwmLevels: [UInt8] = Array(repeating: PWM_LEVEL_DEFAULT, count: WIRE_MAX_PIN_OUTPUTS)

    // Volume Leveller state (firmware factory defaults, overwritten on connect)
    @Published var levellerEnabled: Bool = false
    let leveller = LevellerParameters()

    // I2S configuration state
    @Published var outputSlotTypes: [UInt8] = [0, 0, 0, 0]  // Per-slot OUTPUT_TYPE_*
    @Published var i2sBckPin: UInt8 = 14      // BCK GPIO (LRCLK = BCK + 1)
    @Published var mckEnabled: Bool = false
    @Published var mckPin: UInt8 = 13
    @Published var mckMultiplier: Int = 128   // 128 or 256

    // Input source state
    @Published var inputSource: Int = 0               // 0=USB, 1=SPDIF, 2=I2S, 4/5/6=SPDIF2/3/4
    @Published var inputSourceSupported: Bool = false  // false if firmware STALLs 0xE1
    @Published var spdifRxPin: UInt8 = 11             // GPIO pin for S/PDIF input 1

    // S/PDIF input block (firmware input_enable_plan.md, probed via
    // INPUT.SPDIF_RX_CONFIG).  The block has a switch and a count: while on, inputs
    // 1..count hold their pins and are selectable; while off it holds none.  The
    // count is remembered while off.  `spdifInputCount` is the device's own limit
    // (how many inputs this build has), not the block count.
    @Published var multiSpdifSupported: Bool = false
    @Published var spdifInputCount: Int = 1
    /// GPIO pins for the optional S/PDIF inputs 2/3/4 (indices 1..3).  Always
    /// SPDIF_RX_NUM_INPUTS-1 long; entries past the device's limit are unused.
    @Published var spdifRxPinsExt: [UInt8] = Array(SPDIF_RX_PIN_DEFAULTS.dropFirst())
    /// S/PDIF block switch (INPUT.SPDIF_RX_ENABLE).  On by default on a fresh unit.
    @Published var spdifRxEnabled: Bool = true
    /// S/PDIF block count, 1..spdifInputCount (INPUT.SPDIF_RX_COUNT).
    @Published var spdifRxCount: Int = 1

    // I2S input state (firmware wire format V12+).  `i2sInputSupported` is
    // false on older firmware that STALLs INPUT.I2S_RX_PIN or returns
    // a pre-V12 bulk payload.  See i2s_multi_input.md.
    @Published var i2sInputSupported: Bool = false
    /// I2S input block switch (INPUT.I2S_RX_ENABLE).  While on it holds the clock
    /// pair and the counted data pins, selected or not; the clocks themselves
    /// start only when I2S is selected.
    @Published var i2sInputEnabled: Bool = false
    /// Active I2S input channel count: 2 / 4 / 6 / 8 (1..4 stereo pairs).
    /// Multichannel (>2) is RP2350-only; RP2040 is stereo (always 2).
    @Published var i2sInputChannels: Int = 2
    /// Per-stereo-pair I2S RX data GPIO (pair 0..3).  Pair p carries input
    /// channels 2p, 2p+1.  Pairs 1..3 are RP2350-only.
    @Published var i2sRxPins: [UInt8] = I2S_RX_PIN_DEFAULTS
    @Published var i2sInputRateHz: UInt32 = 48000               // selected I2S input rate

    // I2S clock-slave input mode (firmware wire format V18+).  In SLAVE mode an
    // external master drives BCK/LRCLK and the rate is auto-detected; MASTER
    // (default) keeps DSPi as the clock authority.  `i2sClockModeSupported` is
    // false on firmware that STALLs CLOCK.I2S_CLOCK_MODE.  Live lock
    // state arrives via CLOCK.I2S_SLAVE_STATUS and NOTIFY event 0x09.
    // See i2s_slave_input_spec.md.
    @Published var i2sClockModeSupported: Bool = false
    @Published var i2sClockMode: UInt8 = 0                      // 0=master, 1=slave (live)
    @Published var i2sSlaveStatus: I2sSlaveStatus = I2sSlaveStatus()

    // I2S clock-pin mode (firmware clock_pins_spec.md).  UNIFIED (default) shares
    // one BCK/LRCLK pair for both clock roles; SPLIT gives slave clocking its own
    // pair (`i2sBckPinSlave`, LRCLK = +1), reserved only while SPLIT is active.
    // `i2sClockPinModeSupported` is false on firmware that STALLs 0xFF / reports
    // clock_pin_mode_p1 == 0 in bulk.  Default slave pair 26/27 (RP2350) or 12/13
    // (RP2040); the live value is read back from the device (0xC3 role 1).
    @Published var i2sClockPinModeSupported: Bool = false
    @Published var i2sClockPinMode: UInt8 = 0                   // 0=unified, 1=split
    @Published var i2sBckPinSlave: UInt8 = 26                   // slave-mode BCK; LRCLK = +1

    // ADAT input (firmware wire format V24+, RP2350 only).  A selectable
    // 8-channel input source: one TOSLINK receiver feeds input channels 0..7.
    // `adatInputSupported` is false on firmware that predates the feature (0x6E
    // STALLs) or on RP2040 (the engine is compiled out; 0x6E returns zeros).
    // There is no free default GPIO, so the pin ships unset (0xFF) and must be
    // assigned before the input can be enabled.  Clock mode mirrors I2S: MASTER
    // (default) makes DSPi the rate authority; SLAVE auto-detects the wire rate.
    // Live lock state arrives via INPUT.ADAT_RX_STATUS and NOTIFY
    // event 0x0B.  See adat_input_spec.md.
    @Published var adatInputSupported: Bool = false
    @Published var adatInputEnabled: Bool = false
    @Published var adatInputPin: UInt8 = ADAT_INPUT_PIN_UNSET
    @Published var adatInputClockMode: UInt8 = 0               // 0=master, 1=slave (live)
    @Published var adatInputStatus: AdatInputStatus = AdatInputStatus()

    /// True when the device is actively running the ADAT input in the clock-slave
    /// role (mode is slave AND ADAT is the selected input source).  Gates the
    /// slave-only lock diagnostics in the ADAT input settings UI.
    var adatInputSlaveActive: Bool {
        adatInputClockMode == ADAT_INPUT_CLOCK_MODE_SLAVE && inputSource == INPUT_SOURCE_ADAT
    }

    /// True when ADAT is the selected input source (drives the 8-channel matrix
    /// layout and the live lock indicator).
    var adatInputActive: Bool { inputSource == INPUT_SOURCE_ADAT }

    /// True when the device is actively running in the I2S clock-slave role
    /// (mode is slave AND I2S is the selected input source).  Gates the
    /// rate/MCK relabelling in the I2S settings UI.
    var i2sSlaveActive: Bool { i2sClockMode == I2S_CLOCK_MODE_SLAVE && inputSource == INPUT_SOURCE_I2S }

    /// Max I2S stereo pairs / channels for this platform (RP2350 = 4 pairs / 8 ch,
    /// RP2040 = 1 pair / 2 ch).  Used to gate the multichannel I2S UI.
    var i2sMaxPairs: Int { platformName == "RP2040" ? 1 : I2S_RX_MAX_PAIRS_RP2350 }
    var i2sMaxInputChannels: Int { i2sMaxPairs * 2 }
    /// True when the device can do multichannel (>2) I2S input.
    var supportsMultichannelI2S: Bool { i2sInputSupported && platformName == "RP2350" }
    /// Number of currently-active I2S stereo pairs (count / 2).
    var i2sActivePairs: Int { max(1, i2sInputChannels / 2) }

    // MARK: - S/PDIF input helpers

    /// GPIO pin configured for a S/PDIF input index (0 = input 1, 1..3 = optional).
    func spdifPin(index: Int) -> UInt8 {
        if index == 0 { return spdifRxPin }
        let i = index - 1
        if spdifRxPinsExt.indices.contains(i) { return spdifRxPinsExt[i] }
        return SPDIF_RX_PIN_DEFAULTS[min(index, SPDIF_RX_PIN_DEFAULTS.count - 1)]
    }

    /// Whether a S/PDIF input index is in the block: the block is on and the
    /// index is within its count.  Only such an input holds its pin or can be
    /// selected.
    func spdifInputEnabled(index: Int) -> Bool {
        spdifRxEnabled && index < spdifRxCount
    }

    /// Map a S/PDIF input index (0..3) to its InputSource enum value (1/4/5/6).
    /// The optional sources are contiguous from INPUT_SOURCE_SPDIF2, matching the
    /// firmware's arithmetic helpers.
    func spdifSource(forIndex index: Int) -> Int {
        index == 0 ? INPUT_SOURCE_SPDIF : INPUT_SOURCE_SPDIF2 + (index - 1)
    }

    /// Map an InputSource enum value (1/4/5/6) back to a S/PDIF input index
    /// (0..3), or nil if it isn't a S/PDIF source.
    func spdifIndex(forSource source: Int) -> Int? {
        if source == INPUT_SOURCE_SPDIF { return 0 }
        let i = source - INPUT_SOURCE_SPDIF2 + 1
        return (1..<SPDIF_RX_NUM_INPUTS).contains(i) ? i : nil
    }

    /// True when the block holds more than one S/PDIF input - decides whether
    /// input 1 is labelled "S/PDIF 1" or the bare "S/PDIF".
    var anyOptionalSpdifEnabled: Bool { spdifRxCount > 1 }

    /// The sources the picker offers, in menu order: those the device would
    /// accept now, plus the live source so the picker always shows what is playing.
    var inputSourceOptions: [Int] {
        allInputSources.filter { inputSourceSelectable($0) || $0 == inputSource }
    }

    /// Every source this board has, selectable or not, in menu order.  Source
    /// names are independent of the input blocks, so they list these.
    var allInputSources: [Int] {
        let masks = inputSourceMasks
        return Self.inputSourceMenuOrder.filter(masks.exists)
    }

    static let inputSourceMenuOrder = [INPUT_SOURCE_USB, INPUT_SOURCE_SPDIF, INPUT_SOURCE_SPDIF2,
                                       INPUT_SOURCE_SPDIF3, INPUT_SOURCE_SPDIF4, INPUT_SOURCE_I2S,
                                       INPUT_SOURCE_ADAT, INPUT_SOURCE_BLUETOOTH, INPUT_SOURCE_AIRPLAY,
                                       INPUT_SOURCE_VBAN]

    /// INPUT.SOURCES as last read; nil when the firmware lacks it or the read failed.
    @Published var deviceInputSourceMasks: InputSourceMasks?

    /// The one source of truth for which sources exist and which are offered.
    var inputSourceMasks: InputSourceMasks { deviceInputSourceMasks ?? fallbackInputSourceMasks }

    /// The masks rebuilt from the individual input settings, for firmware without INPUT.SOURCES.
    var fallbackInputSourceMasks: InputSourceMasks {
        var valid = InputSourceMasks.bit(INPUT_SOURCE_USB)
        for i in 0..<(multiSpdifSupported ? spdifInputCount : 1) { valid |= InputSourceMasks.bit(spdifSource(forIndex: i)) }
        if i2sInputSupported { valid |= InputSourceMasks.bit(INPUT_SOURCE_I2S) }
        if adatInputSupported { valid |= InputSourceMasks.bit(INPUT_SOURCE_ADAT) }
        if bluetoothInputSupported { valid |= InputSourceMasks.bit(INPUT_SOURCE_BLUETOOTH) }
        if airplayInputSupported { valid |= InputSourceMasks.bit(INPUT_SOURCE_AIRPLAY) }
        if vbanInputSupported { valid |= InputSourceMasks.bit(INPUT_SOURCE_VBAN) }

        let spdifCount = multiSpdifSupported ? min(spdifRxCount, spdifInputCount) : 1
        var selectable = InputSourceMasks.bit(INPUT_SOURCE_USB)
        for i in 0..<max(0, spdifCount) where spdifRxEnabled { selectable |= InputSourceMasks.bit(spdifSource(forIndex: i)) }
        if i2sInputSupported && i2sInputEnabled { selectable |= InputSourceMasks.bit(INPUT_SOURCE_I2S) }
        if adatInputSupported && adatInputEnabled && adatInputPin != ADAT_INPUT_PIN_UNSET {
            selectable |= InputSourceMasks.bit(INPUT_SOURCE_ADAT)
        }
        if bluetoothInputSupported && bluetoothInputEnabled { selectable |= InputSourceMasks.bit(INPUT_SOURCE_BLUETOOTH) }
        if airplayInputSupported && airplayInputEnabled { selectable |= InputSourceMasks.bit(INPUT_SOURCE_AIRPLAY) }
        if vbanInputSupported && vbanInputEnabled { selectable |= InputSourceMasks.bit(INPUT_SOURCE_VBAN) }
        return InputSourceMasks(valid: valid, selectable: selectable)
    }

    /// The sources the firmware keeps a name slot for (AirPlay and VBAN have none).
    var nameableInputSources: [Int] { allInputSources.filter { $0 < INPUT_SOURCE_NAME_SLOTS } }

    /// Radio builds report Bluetooth in RADIO.WL_SOURCES (see fetchWirelessInputConfig()).
    @Published var bluetoothInputSupported: Bool = false
    /// The stored Bluetooth sink switch, the Bluetooth source's "block".
    @Published var bluetoothInputEnabled: Bool = false
    /// Shown when the device refuses Bluetooth as the source because its input is off.
    static let bluetoothSourceOffMessage = "Bluetooth input is off. Turn it on in Settings > Inputs."
    /// AirPlay images on RP2350 report an AirPlay row that is an input (see fetchWirelessInputConfig()).
    @Published var airplayInputSupported: Bool = false
    /// The stored AirPlay enable, the AirPlay source's "block".
    @Published var airplayInputEnabled: Bool = false
    static let airplaySourceOffMessage = "AirPlay input is off. Turn it on in Settings > Inputs."
    /// AirPlay images on RP2350 also report a VBAN row that is an input (see fetchWirelessInputConfig()).
    @Published var vbanInputSupported: Bool = false
    /// The stored VBAN enable, the VBAN source's "block".
    @Published var vbanInputEnabled: Bool = false
    static let vbanSourceOffMessage = "VBAN input is off. Turn it on in Settings > Inputs."

    /// The sources with no pin block: a radio switch in RADIO.WL_SOURCES is what makes each selectable.
    static let wirelessInputSources = [INPUT_SOURCE_BLUETOOTH, INPUT_SOURCE_AIRPLAY, INPUT_SOURCE_VBAN]

    static func sourceOffMessage(_ source: Int) -> String {
        switch source {
        case INPUT_SOURCE_AIRPLAY: return airplaySourceOffMessage
        case INPUT_SOURCE_VBAN: return vbanSourceOffMessage
        default: return bluetoothSourceOffMessage
        }
    }

    /// Whether the device would accept `source` now (firmware input_source_selectable).
    func inputSourceSelectable(_ source: Int) -> Bool {
        inputSourceMasks.isSelectable(source)
    }

    /// User names per input source ID, device-global (not per preset).  Empty
    /// means unnamed.  `inputSourceNamesSupported` stays false on firmware
    /// that predates the names (see fetchInputSourceNames()).
    @Published var inputSourceNames: [String] = Array(repeating: "", count: INPUT_SOURCE_NAME_SLOTS)
    @Published var inputSourceNamesSupported: Bool = false

    /// The board's own name, device-global; empty means unnamed.
    /// `deviceNameSupported` stays false on firmware without SYS.DEVICE_NAME.
    @Published var deviceName: String = "" {
        didSet {
            if let d = selectedDevice, !d.isRemote, knownDeviceNames[d.serial] != deviceName {
                knownDeviceNames[d.serial] = deviceName
            }
        }
    }
    @Published var deviceNameSupported: Bool = false
    /// Last name read from each local board this session, so the picker can
    /// show names for boards that are not the connected one.
    @Published private(set) var knownDeviceNames: [String: String] = [:]

    /// Picker title: a local board's own name once known.  Boards reached through
    /// a hub already carry the hub's inventory name.
    /// A board with several routes is named without one; its submenu says how.
    func deviceTitle(_ device: DSPiDevice) -> String {
        if !device.isRemote || device.hasMultipleRoutes,
           let name = knownDeviceNames[device.serial], !name.isEmpty {
            return name
        }
        return device.hasMultipleRoutes ? device.baseName : device.displayName
    }

    /// What the device can store and the front panel can draw: printable
    /// ASCII, at most 31 characters.
    static func sanitizeInputSourceName(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: name.unicodeScalars.lazy.filter { $0.value >= 32 && $0.value < 127 }
                                       .prefix(INPUT_SOURCE_NAME_LEN - 1))
        return String(scalars)
    }

    /// A stored 32-byte name as shown to the user: up to the first NUL, ASCII.
    static func decodeInputSourceName(_ data: Data) -> String {
        let end = data.firstIndex(of: 0) ?? data.endIndex
        return String(data: data[data.startIndex..<end], encoding: .ascii) ?? ""
    }

    /// User-facing title for an input-source value: the user's name when one is
    /// set, otherwise the built-in label.
    func inputSourceTitle(_ source: Int) -> String {
        if inputSourceNames.indices.contains(source), !inputSourceNames[source].isEmpty {
            return inputSourceNames[source]
        }
        return builtInInputSourceTitle(source)
    }

    func builtInInputSourceTitle(_ source: Int) -> String {
        switch source {
        case INPUT_SOURCE_USB:    return "USB"
        case INPUT_SOURCE_SPDIF:  return anyOptionalSpdifEnabled ? "S/PDIF 1" : "S/PDIF"
        case INPUT_SOURCE_SPDIF2: return "S/PDIF 2"
        case INPUT_SOURCE_SPDIF3: return "S/PDIF 3"
        case INPUT_SOURCE_SPDIF4: return "S/PDIF 4"
        case INPUT_SOURCE_I2S:    return "I2S"
        case INPUT_SOURCE_ADAT:   return "ADAT"
        case INPUT_SOURCE_BLUETOOTH: return "Bluetooth"
        case INPUT_SOURCE_AIRPLAY: return "AirPlay"
        case INPUT_SOURCE_VBAN: return "VBAN"
        default: return "Source \(source)"
        }
    }

    // LG Sound Sync — per-preset enable for LG TV optical-out volume decode.
    // `lgSoundSyncSupported` is set when V8+ bulk data is parsed or when an
    // explicit fetch returns a value.  Live runtime status (present/volume/
    // muted) is observed by StatsViewModel rather than mirrored here.
    @Published var lgSoundSyncEnabled: Bool = false
    @Published var lgSoundSyncSupported: Bool = false

    // AC-3 / DTS decoding on the S/PDIF input (see BitstreamDecode.swift).
    // `decodeConfigSupported` is set by a successful INPUT.DECODE_CONFIG read,
    // which answers on both platforms; only RP2350 actually decodes.
    @Published var decodeConfigSupported: Bool = false
    @Published var decodeConfig: DecodeConfig = .defaults
    /// Live receiver view, from NOTIFY_EVT_SPDIF_FORMAT and status reads.
    @Published var bitstreamStatus = SpdifBitstreamStatus()

    /// The device decodes AC-3 and DTS (RP2350), rather than only muting them.
    var bitstreamDecodeCapable: Bool { decodeConfigSupported && platformName == "RP2350" }

    /// A S/PDIF input is the source and inputs 0-5 carry a decoded stream.
    var spdifDecodeActive: Bool {
        Self.isSpdifSource(inputSource) && bitstreamStatus.isDecoding
    }

    static func isSpdifSource(_ source: Int) -> Bool {
        [INPUT_SOURCE_SPDIF, INPUT_SOURCE_SPDIF2, INPUT_SOURCE_SPDIF3, INPUT_SOURCE_SPDIF4].contains(source)
    }

    // DAC hardware mute — board-level config that drives a GPIO pin into
    // the DAC's mute input before clock-stop on pipeline reset.  Per-board
    // attribute, persisted in the firmware's directory sector (not per
    // preset).  `dacHwMuteSupported` flips true when the firmware responds
    // to OUTPUT.DAC_MUTE_CONFIG (V10+ wire format).
    @Published var dacHwMuteConfig: DacHwMuteConfig = DacHwMuteConfig()
    @Published var dacHwMuteSupported: Bool = false

    // Output latency - the ring fill target, chosen from the device's own option
    // table and stored device-globally (not per preset).  Which options run as
    // themselves depends on the input source and rate, so the table is re-read
    // whenever those may have moved.  `outputLatencySupported` stays false on
    // firmware that STALLs OUTPUT.LATENCY_STATUS.
    @Published var outputLatencySupported: Bool = false
    @Published var outputLatencyStatus: OutputLatencyStatus = OutputLatencyStatus()
    @Published var outputLatencyOptions: [OutputLatencyOption] = []

    // ADAT bulk output — streams all 8 main output channels as one ADAT
    // lightpipe signal on a single GPIO (RP2350 only).  `adatSupported` flips
    // true when the firmware answers OUTPUT.ADAT_TX_STATUS; older firmware
    // and RP2040 STALL / return zeros and the Outputs page hides the section.
    // Config (enable + pin) is part of the IO block governed by
    // `presetOutputConfigMode`; `adatStatus` is the live engine state, refreshed
    // by polling and by the NOTIFY_EVT_ADAT_STATE push.  See adat_output_spec.md.
    @Published var adatSupported: Bool = false
    @Published var adatEnabled: Bool = false
    @Published var adatPin: UInt8 = ADAT_PIN_DEFAULT
    @Published var adatStatus: AdatStatus = AdatStatus()

    // External control interfaces (UART / I2C target) - device-level config
    // exposing the vendor-command surface to an external microcontroller.
    // `controlInterfacesSupported` flips true when the firmware answers
    // XPORT.STATUS; older firmware STALLs and the Settings
    // page hides itself.  See control_interfaces_spec.md.
    @Published var uartCtrlConfig: UartCtrlConfig = UartCtrlConfig()
    @Published var i2cCtrlConfig: I2cCtrlConfig = I2cCtrlConfig()
    @Published var ctrlIfaceStatus: CtrlIfaceStatus = CtrlIfaceStatus()
    @Published var controlInterfacesSupported: Bool = false

    // Control Surfaces - user-wired physical controls (buttons, switches, pots,
    // encoders, indicator LEDs) bound to firmware parameters on spare GPIOs.
    // Device-global config (stored in the preset directory, survives factory
    // reset).  `controlSurfacesSupported` flips true when the firmware answers
    // CS.CAPS; older firmware STALLs and the Settings page hides
    // itself.  The picker UI is built entirely from the device-served caps
    // (`csCaps` + `csNounDescs`), never from hardcoded tables (spec §4).  See
    // control_surfaces_spec.md.
    @Published var controlSurfacesSupported: Bool = false
    @Published var csCaps: CsCapsHeader = CsCapsHeader()
    @Published var csNounDescs: [CsNounDesc] = []
    @Published var csBindings: [CsBinding] = Array(repeating: CsBinding(), count: CS_MAX_BINDINGS)
    @Published var csStatus: CsStatusPacket = CsStatusPacket()
    /// Device-persistent per-slot names (spec §3.4), read at connect and written
    /// on rename.  Empty = unnamed.  These are directory metadata, outside the
    /// Apply/Save/Revert preview: a name SET persists immediately.
    @Published var csNames: [String] = Array(repeating: "", count: CS_MAX_BINDINGS)
    /// Learned IR remote-button commands (spec §2.7), one per sub-slot.  Only
    /// meaningful while a CS_TYPE_IR component (the receiver) is configured.
    @Published var csIrCommands: [IrCommand] = Array(repeating: IrCommand(), count: CS_MAX_IR_COMMANDS)
    /// True while a v3 firmware exposes the IR receiver component + command table
    /// (caps `max_ir_commands` > 0 and the type table carries CS_TYPE_IR).
    var csIrSupported: Bool {
        csCaps.maxIrCommands > 0 && csCaps.typeCount > UInt8(CS_TYPE_IR)
    }
    /// True when the firmware honours the binding's on/off indicator delays
    /// (caps v8).  Nothing in the structure changes, so this is the only signal:
    /// a v7 device rejects a binding carrying a non-zero delay outright (its
    /// reserved2 all-zero check), which is why the fields stay hidden below v8.
    var csIndicatorDelaysSupported: Bool { csCaps.capsVersion >= 8 }
    /// True when the firmware honours `CsBinding.base_bright` (caps v12).  It
    /// sits in a byte a pre-v12 device checks is zero, so the same reasoning as
    /// the delays applies: the field stays hidden, and zero, below v12.
    var csLedBrightnessSupported: Bool { csCaps.capsVersion >= 12 }

    // Target groups and macros (caps v9).  Device-global like the bindings, in
    // the same directory and under the same Apply / Save / Revert preview.
    @Published var csGroups: [CsGroup] = Array(repeating: CsGroup(), count: CS_MAX_GROUPS)
    @Published var csMacros: [CsMacro] = Array(repeating: CsMacro(), count: CS_MAX_MACROS)
    @Published var csExtStatus: CsExtStatusPacket = CsExtStatusPacket()
    /// True when the firmware exposes groups in the untyped 36-byte form
    /// (caps v27).  Older typed records are not read live: Console and
    /// firmware ship as a matched pair.
    var csGroupsSupported: Bool { csCaps.maxGroups > 0 && csCaps.capsVersion >= CS_GROUP_UNTYPED_CAPS }
    var csMacrosSupported: Bool { csCaps.maxMacros > 0 && csCaps.maxMacroSteps > 0 }
    /// Group / macro slot counts to show, clamped to what the app allocates.
    var csGroupCount: Int { csGroupsSupported ? min(Int(csCaps.maxGroups), CS_MAX_GROUPS) : 0 }
    /// Resolves group members against this device's channel layout.
    var csGroupResolver: CsGroupResolver {
        CsGroupResolver(inputCount: chOut1, outputCount: numOutputChannels)
    }
    var csMacroCount: Int { min(Int(csCaps.maxMacros), CS_MAX_MACROS) }
    var csMacroStepCount: Int { min(Int(csCaps.maxMacroSteps), CS_MAX_MACRO_STEPS) }

    // I2C display (caps v10).  One display per device; its component lives in
    // the ordinary binding table, while what it shows is this config plus a
    // page table, both device-global and under the same Save / Revert.
    @Published var csDisplayCfg: CsDisplayCfg = CsDisplayCfg()
    @Published var csDisplayPages: [CsDisplayPage] = Array(repeating: CsDisplayPage(), count: CS_MAX_DISPLAY_PAGES)
    @Published var csDisplayStatus: CsDisplayStatus = CsDisplayStatus()
    /// Page slots and model count the device serves from CS.DISPLAY_CAPS.
    @Published var csDisplayMaxPages: UInt8 = 0
    @Published var csDisplayModelCount: UInt8 = 0
    /// Outcome of the last display config or page write.  They apply live with
    /// no Apply button to report against, so without this a rejected edit would
    /// simply revert on the next read with nothing said.
    @Published var csDisplayLastStatus: UInt8 = PIN_CONFIG_SUCCESS
    /// True when the firmware offers the display component.  Read from the caps
    /// type table rather than the version, the same self-describing rule the
    /// rest of the page follows.
    var csDisplaySupported: Bool { csCaps.typeCount > UInt8(CS_TYPE_DISPLAY) }
    /// True when IR commands may carry CS_FLAG_GROUP (caps v10).  Bundled with
    /// the display component, so the type table answers for it as well - a
    /// pre-v10 device rejects a grouped IR record at validation.
    var csIrGroupsSupported: Bool { csDisplaySupported && csGroupsSupported }
    /// True when the display honours the per-line alignment fields (caps v11).
    /// Nothing about the record changes, so the version is the only signal: a
    /// v10 device rejects a config carrying either field set.
    var csDisplayAlignSupported: Bool { csDisplaySupported && csCaps.capsVersion >= 11 }
    /// True when a page may carry CS_DPAGE_BAR (caps v13), same reasoning.
    var csDisplayBarSupported: Bool { csDisplaySupported && csCaps.capsVersion >= 13 }
    /// True when the scroll speed means something: caps v24 honours the byte,
    /// and only a build serving text pages (the radio) ever scrolls.
    var csDisplayScrollSupported: Bool {
        csDisplaySupported && csCaps.capsVersion >= 24
            && csNounDescs.contains { $0.kind == CS_KIND_TEXT && $0.isDisplayable }
    }
    /// Page slots to show, clamped to what the app allocates.
    var csDisplayPageCount: Int {
        let n = Int(csDisplayMaxPages)
        return n > 0 ? min(n, CS_MAX_DISPLAY_PAGES) : CS_MAX_DISPLAY_PAGES
    }
    // Auxiliary outputs (caps v18).  An output is a CS_TYPE_AUX_OUT / _PWM
    // binding, so its config lives in `csBindings` / `csNames` under the shared
    // Save / Revert.  Only the live on/off flag and 8.8 level are here, indexed
    // by binding slot: runtime values that never reach flash on change and are
    // pushed back by NOTIFY_EVT_CS_AUX whenever anything moves one.  See
    // control_surfaces_aux_spec.md.
    @Published var csAuxState: [Bool] = Array(repeating: false, count: CS_MAX_BINDINGS)
    @Published var csAuxLevel: [UInt16] = Array(repeating: 0, count: CS_MAX_BINDINGS)
    /// True when the firmware has the aux component types.  The type table is
    /// the signal; a pre-v18 device STALLs 0x04-0x07 anyway (aux spec §2.3).
    var csAuxSupported: Bool {
        csCaps.capsVersion >= 18 && csCaps.typeCount > UInt8(CS_TYPE_AUX_PWM)
    }

    /// Display name for an aux output: its slot name, else the "Aux N" the
    /// device's own display pages use, with N = slot + 1 (aux spec §6.4).
    func csAuxName(_ slot: Int) -> String {
        if csNames.indices.contains(slot), !csNames[slot].isEmpty { return csNames[slot] }
        return "Aux \(slot + 1)"
    }

    /// The slot holding the display component, if one is configured.
    var csDisplaySlot: Int? {
        (0..<min(csBindings.count, CS_MAX_BINDINGS)).first {
            Int(csBindings[$0].type) == CS_TYPE_DISPLAY
        }
    }

    /// Display name for a group slot, falling back to its index when unnamed.
    func csGroupName(_ index: Int) -> String {
        guard csGroups.indices.contains(index) else { return "Group \(index + 1)" }
        let n = csGroups[index].name
        return n.isEmpty ? "Group \(index + 1)" : n
    }

    /// Display name for a macro slot, falling back to its index when unnamed.
    func csMacroName(_ index: Int) -> String {
        guard csMacros.indices.contains(index) else { return "Macro \(index + 1)" }
        let n = csMacros[index].name
        return n.isEmpty ? "Macro \(index + 1)" : n
    }
    /// The live Control Surfaces config as of the last moment the device
    /// reported it clean (matching flash): the connect load, a Save, or a
    /// Revert.  Compared against the current live config so a false "unsaved
    /// changes" banner is suppressed when live edits net back to the saved
    /// state (e.g. add a control then delete it).  The firmware's dirty flag is
    /// sticky - it's set on every live SET and only cleared by Save/Revert, so
    /// it cannot represent net-zero churn on its own.  nil until we first
    /// observe a clean device, in which case we trust the firmware flag.
    private var csCleanBindings: [CsBinding]? = nil
    private var csCleanIrCommands: [IrCommand]? = nil
    private var csCleanNames: [String]? = nil
    private var csCleanGroups: [CsGroup]? = nil
    private var csCleanMacros: [CsMacro]? = nil
    private var csCleanDisplayCfg: CsDisplayCfg? = nil
    private var csCleanDisplayPages: [CsDisplayPage]? = nil

    /// True when the live Control Surfaces config has unsaved preview changes.
    /// Requires the firmware's sticky dirty flag AND a real difference from the
    /// last-saved baseline, so add-then-remove (which leaves live == flash but
    /// keeps the firmware flag set) no longer strands the banner.  Names are
    /// part of the preview (spec 3.4/3.5), so a rename counts here too.
    var csDirty: Bool {
        guard csStatus.dirty else { return false }
        guard let cleanBindings = csCleanBindings, let cleanIr = csCleanIrCommands,
              let cleanNames = csCleanNames, let cleanGroups = csCleanGroups,
              let cleanMacros = csCleanMacros,
              let cleanDisplayCfg = csCleanDisplayCfg,
              let cleanDisplayPages = csCleanDisplayPages else {
            return true   // no known-clean baseline: defer to the firmware flag
        }
        // Groups and macros share the one dirty flag and the one Save, so an
        // edit to either has to keep the banner up on its own.
        return csBindings != cleanBindings || csIrCommands != cleanIr || csNames != cleanNames
            || csGroups != cleanGroups || csMacros != cleanMacros
            || csDisplayCfg != cleanDisplayCfg || csDisplayPages != cleanDisplayPages
    }

    /// Record the current live config as the clean (== flash) baseline.  Call
    /// on the main thread once the device reports it matches flash: after the
    /// connect load, a successful Save, or a Revert.
    func captureCsCleanSnapshot() {
        csCleanBindings = csBindings
        csCleanIrCommands = csIrCommands
        csCleanNames = csNames
        csCleanGroups = csGroups
        csCleanMacros = csMacros
        csCleanDisplayCfg = csDisplayCfg
        csCleanDisplayPages = csDisplayPages
    }

    // Test signal generator (siggen) - onboard measurement/diagnostic signals
    // injected into the output mix buffers.  Transient only: never persisted,
    // stopped by preset load / factory reset.  `siggenSupported` flips true
    // when the firmware answers MEAS.SIGGEN_CAPS; older firmware
    // STALLs and the Tools window shows an unsupported notice.  `siggenDraft`
    // is the host-side editing config (what Start sends); `siggenStatus` is
    // the live engine state, refreshed by polling and by the
    // NOTIFY_EVT_SIGGEN_STATE push.  See test_signals_spec.md.
    @Published var siggenSupported: Bool = false
    @Published var siggenCaps: SiggenCapsHeader = SiggenCapsHeader()
    @Published var siggenTypeDescs: [SiggenTypeDesc] = []
    @Published var siggenDraft: SiggenConfig = SiggenConfig(
        signalType: SIGGEN_SINE, channelMask: 0x0003, p1: 1000)
    @Published var siggenStatus: SiggenStatus = SiggenStatus()

    /// Device-served parameter descriptor table for a type, or nil before the
    /// caps fetch (the UI falls back to the spec §2 defaults table).
    func siggenTypeDesc(for type: UInt8) -> SiggenTypeDesc? {
        siggenTypeDescs.first { $0.id == type }
    }

    // Preset state
    @Published var presetOccupied: UInt16 = 0
    @Published var presetNames: [String] = Array(repeating: "", count: 10)
    @Published var activePresetSlot: Int = 0      // 0-9, always valid
    @Published var presetStartupMode: Int = 0     // 0 = specified default, 1 = last active
    @Published var presetDefaultSlot: Int = 0
    @Published var presetOutputConfigMode: Int = OUTPUT_CONFIG_MODE_WITH_PRESET
    @Published var presetMasterVolumeMode: Int = MASTER_VOLUME_MODE_INDEPENDENT

    // Mirror into the lightweight PlatformInfo.shared so the menu bar can
    // observe the platform without observing this high-frequency object. Both
    // call sites set this on the main thread, so the mirror update is safe.
    @Published var platformName: String = "" {
        didSet {
            if PlatformInfo.shared.name != platformName {
                PlatformInfo.shared.name = platformName
            }
        }
    }

    /// Device MAX input channels, read from the bulk header (byte 4): 2 for
    /// RP2040, 8 for RP2350.  This is the capability flag and also defines the
    /// channel-index base for outputs (CH_OUT_1 = num_input_channels).  Defaults
    /// to the stereo base until the first bulk fetch.
    @Published var numInputChannels: Int = BASE_MATRIX_INPUTS

    /// Live ACTIVE input count (2/4/6/8), driven by the host's USB audio format.
    /// Read from the status packet and the NOTIFY_EVT_INPUT_FORMAT push.  This is
    /// the device's view: it collapses to a stereo fallback whenever the host
    /// drops the USB streaming interface to alt 0 (idle), so it is NOT used for
    /// layout directly - see `effectiveInputChannels`.  Always >= 2.
    @Published var activeInputChannels: Int = BASE_MATRIX_INPUTS

    /// Host-selected USB output channel count (2/4/6/8) read from CoreAudio, or
    /// nil when the DSPi's CoreAudio device can't be resolved.  Unlike the device
    /// report this survives the host idling to USB alt 0, so it is the
    /// authoritative source for how many input strips to lay out.  Driven by
    /// HostAudioFormatMonitor.
    @Published var hostConfiguredInputChannels: Int? = nil

    /// True when the device supports multichannel (>2) USB input: an RP2350 on
    /// V16 firmware reporting 8 inputs.  Gates all multichannel UI (spec §4).
    var supports8chInput: Bool {
        platformName == "RP2350"
            && firmwareWireFormatVersion == WIRE_FORMAT_VERSION
            && numInputChannels == MAX_MATRIX_INPUTS
    }

    /// First output's unified channel index (CH_OUT_1 = device max inputs).
    /// 8 on RP2350, 2 on RP2040.  Output EQ channel = output index + chOut1.
    var chOut1: Int { platformName == "RP2040" ? BASE_MATRIX_INPUTS : MAX_MATRIX_INPUTS }

    /// Unified EQ/channel index for a matrix output index.
    func eqChannel(forOutput output: Int) -> Int { output + chOut1 }

    /// Effective input channel count for layout (>= 2, <= chOut1).  The count is
    /// governed by whichever source is active:
    ///   - USB: the host-selected USB format from CoreAudio (which stays correct
    ///     while the device idles to alt 0), falling back to the live
    ///     device-reported active count only when CoreAudio can't be resolved.
    ///   - S/PDIF (1/4/5/6): stereo, or six while an AC-3 / DTS stream decodes.
    ///   - I2S: the configured I2S input channel count (2/4/6/8).
    /// CoreAudio only reflects the USB stream's format, so it must not drive the
    /// layout when a non-USB source is selected.
    var effectiveInputChannels: Int {
        let base: Int
        switch inputSource {
        case INPUT_SOURCE_SPDIF, INPUT_SOURCE_SPDIF2, INPUT_SOURCE_SPDIF3, INPUT_SOURCE_SPDIF4:
            base = bitstreamStatus.isDecoding ? DECODED_INPUT_CHANNELS : BASE_MATRIX_INPUTS
        case INPUT_SOURCE_I2S:
            base = i2sInputChannels
        case INPUT_SOURCE_ADAT:
            base = 8   // ADAT is always 8 channels (input channels 0..7)
        case INPUT_SOURCE_BLUETOOTH, INPUT_SOURCE_AIRPLAY, INPUT_SOURCE_VBAN:
            base = BASE_MATRIX_INPUTS   // A2DP, AirPlay and VBAN are stereo
        default:   // USB (or firmware without input switching, which reports USB)
            base = hostConfiguredInputChannels ?? activeInputChannels
        }
        return max(BASE_MATRIX_INPUTS, min(base, chOut1))
    }

    /// Number of input strips to render (sidebar + matrix).
    var numMatrixInputs: Int { effectiveInputChannels }

    // MARK: - Input Pair Links

    /// Number of linkable adjacent input pairs (1/2, 3/4, 5/6, 7/8).
    static let inputPairCount = MAX_MATRIX_INPUTS / 2
    /// Pair 0 (inputs 1/2) linked, matching the long-standing Link L/R default.
    static let defaultLinkedInputPairs: UInt8 = 0b0000_0001

    /// Pair index for an input channel, or nil for anything that isn't an input.
    func inputPair(for channel: Int) -> Int? {
        guard channel >= 0, channel < chOut1 else { return nil }
        return channel / 2
    }

    func isInputPairLinked(_ pair: Int) -> Bool {
        guard pair >= 0, pair < Self.inputPairCount else { return false }
        return linkedInputPairs & (UInt8(1) << pair) != 0
    }

    func setInputPairLinked(_ pair: Int, _ linked: Bool) {
        guard pair >= 0, pair < Self.inputPairCount else { return }
        if linked {
            linkedInputPairs |= UInt8(1) << pair
        } else {
            linkedInputPairs &= ~(UInt8(1) << pair)
        }
    }

    /// The channel an edit on `channel` must be mirrored onto, or nil when the
    /// channel isn't half of a linked pair.  Both halves have to be live, so
    /// dropping to fewer active inputs suspends the higher pairs' links without
    /// forgetting them - they come back when those channels do.
    func linkedPartner(of channel: Int) -> Int? {
        guard let pair = inputPair(for: channel), isInputPairLinked(pair) else { return nil }
        let partner = channel ^ 1
        guard channel < numMatrixInputs, partner < numMatrixInputs else { return nil }
        return partner
    }

    /// Settings that differ between the two halves of a pair.  Linking only
    /// mirrors *future* edits, so anything already divergent stays that way
    /// unless it's reconciled at the moment the link is made.
    ///
    /// Band data that hasn't been fetched yet (an empty side) reports no
    /// mismatch rather than a false one - there's nothing to copy either way.
    func inputPairMismatch(_ a: Int, _ b: Int) -> (bands: Bool, preamp: Bool) {
        let bandsA = channelData[a] ?? []
        let bandsB = channelData[b] ?? []
        let bands = bandsA.isEmpty || bandsB.isEmpty ? false : bandsA != bandsB
        // Trims are stored rounded to 0.1 dB, so anything finer is noise.
        let preamp = abs(preampValue(a) - preampValue(b)) > 0.05
        return (bands, preamp)
    }

    /// Input trim for a channel, 0 for an index outside the preamp array.
    func preampValue(_ channel: Int) -> Float {
        preampDB.indices.contains(channel) ? preampDB[channel] : 0
    }

    /// Reapply the link mask stored for a device.  Called when the selected
    /// device changes; an absent serial (no device) leaves the current mask
    /// alone rather than resetting it on every disconnect.
    func restoreInputPairLinks(forSerial serial: String?) {
        guard let serial, !serial.isEmpty else { return }
        let restored = Self.loadLinkedInputPairs(serial: serial)
        guard restored != linkedInputPairs else { return }
        isRestoringInputPairLinks = true
        linkedInputPairs = restored
        isRestoringInputPairLinks = false
        refreshLinkedVisibility()
    }

    private static func linkedInputPairsKey(_ serial: String) -> String {
        "linkedInputPairs.\(serial)"
    }

    static func storeLinkedInputPairs(_ mask: UInt8, serial: String?) {
        guard let serial, !serial.isEmpty else { return }
        UserDefaults.standard.set(Int(mask), forKey: linkedInputPairsKey(serial))
    }

    static func loadLinkedInputPairs(serial: String?) -> UInt8 {
        guard let serial, !serial.isEmpty,
              let stored = UserDefaults.standard.object(forKey: linkedInputPairsKey(serial)) as? Int
        else { return defaultLinkedInputPairs }
        return UInt8(truncatingIfNeeded: stored)
    }

    // Firmware version decoded from SYS.PLATFORM by
    // FirmwareVersion.fromPlatformReply.  nil from disconnect until the
    // connected device's fetchPlatform() lands.
    @Published var firmwareVersion: (major: Int, minor: Int, patch: Int, beta: Int)? = nil

    /// How the connected device's firmware compares with the version this
    /// Console build expects.  nil while disconnected, before the first
    /// `fetchPlatform()`, or if the app's own bundle version is unparseable -
    /// in every one of those cases we know too little to tell the user
    /// anything, so callers must stay silent rather than guess.
    var firmwareMatch: FirmwareMatch? {
        guard let device = deviceFirmwareVersion,
              let expected = FirmwareVersion.expected else { return nil }
        if device == expected { return .match }
        return device < expected ? .deviceOlder : .deviceNewer
    }

    /// Version of a local board running 1.1.6 or older.  Such a board is never
    /// attached, so `isDeviceConnected` stays false, but its version is known
    /// from the probe and is all the firmware update flow needs.
    @Published var legacyFirmwareVersion: FirmwareVersion? = nil

    /// The connected board's firmware, from SYS.PLATFORM on a paged board or
    /// from the old GET_PLATFORM on a legacy one.  nil when neither is known.
    var deviceFirmwareVersion: FirmwareVersion? {
        if let legacy = legacyFirmwareVersion { return legacy }
        guard isDeviceConnected, let v = firmwareVersion else { return nil }
        return FirmwareVersion(v.major, v.minor, v.patch, v.beta)
    }

    /// A board the update flow can restart into its bootloader: a connected
    /// paged board, or a local legacy one, but never one reached through a
    /// DSPi Link hub (see `isRemoteBoard`).
    var canEnterBootloader: Bool {
        !isRemoteBoard && (isDeviceConnected || legacyFirmwareVersion != nil)
    }

    /// The selected board is reached through a DSPi Link hub. This Console's
    /// installer copies a UF2 to a BOOTSEL drive on this computer, so it can
    /// only update a board plugged in here: a bootloader request sent through
    /// the hub would leave the board in BOOTSEL on the hub's side, where a
    /// bridge has nothing to flash it with. Remote install is `fw.install`
    /// (spec 7.8), which this Console does not implement yet.
    var isRemoteBoard: Bool { selectedDevice?.isRemote == true }

    /// The hub the selected board is reached through, for messages.
    var remoteHubName: String? { selectedDevice?.hub?.hubName }

    /// Bulk wire-format version (WIRE_FORMAT_VERSION), captured from byte 0 of
    /// the last STORE.ALL_PARAMS reply.  This - not the firmware release
    /// version, which lagged behind - is the reliable signal for filter-type
    /// capabilities: the crossover-type renumber and first-order all-pass
    /// shipped in V13, the first-order shelves in V14.  0 before the first
    /// successful bulk fetch.
    @Published var firmwareWireFormatVersion: Int = 0

    /// First-order all-pass (FilterType.allPass1) shipped in wire format V13,
    /// which also renumbered the crossover types to 32..63.  Hidden from the
    /// PEQ picker until we've confirmed a V13+ firmware so we never send the
    /// new type byte (or the renumbered crossover values) to firmware that
    /// would misinterpret it.
    var firmwareSupportsFirstOrderAllPass: Bool { firmwareWireFormatVersion >= 13 }

    /// First-order low/high shelves (FilterType.lowShelf1 / .highShelf1)
    /// shipped in wire format V14.  Hidden from the PEQ picker until confirmed.
    var firmwareSupportsFirstOrderShelves: Bool { firmwareWireFormatVersion >= 14 }

    /// First-order low/high pass (FilterType.lowPass1 / .highPass1) arrived as
    /// an enum-only addition that never bumped the wire format, so there is no
    /// version that marks them exactly.  V27 is ambiguous - it was bumped on
    /// main while the filter branch was still in flight, so early V27 builds
    /// lack the types and post-merge V27 builds have them - which leaves V28 as
    /// the first version that unambiguously carries them.  A post-merge V27
    /// build loses nothing but the 6 dB/oct menu entries.
    var firmwareSupportsFirstOrderPass: Bool { firmwareWireFormatVersion >= 28 }

    /// Volume-leveller detector/apply channel masks (cmds 0xDE/0xDF) shipped in
    /// wire format V18.  Older firmware levels on a fixed channel set, so the
    /// mask grid is hidden and the app leaves both masks alone.
    var firmwareSupportsLevellerMasks: Bool { firmwareWireFormatVersion >= 18 }

    /// True when the connected firmware can represent a filter type.  Every
    /// path that writes bands the user didn't pick one at a time (file import,
    /// configuration import) checks this first: an unrecognised type byte is
    /// rejected or misread by the firmware rather than ignored.
    ///
    /// Only meaningful while connected - every capability flag reads false
    /// before we've confirmed a version, and an offline edit is re-validated
    /// when a device next connects.
    func firmwareSupports(filterType type: FilterType) -> Bool {
        guard isDeviceConnected else { return true }
        switch type {
        case .notch:                  return firmwareSupportsNotch
        case .allPass:                return firmwareSupportsAllPass
        case .allPass1:               return firmwareSupportsFirstOrderAllPass
        case .lowShelf1, .highShelf1: return firmwareSupportsFirstOrderShelves
        case .lowPass1, .highPass1:   return firmwareSupportsFirstOrderPass
        case .linkwitzTransform:      return firmwareSupportsLinkwitzTransform
        default:                      return !type.isCrossover || firmwareSupportsCrossover
        }
    }

    /// Per-output loudness mask (cmds 0xFA/0xFB) shipped in wire format V19.
    /// Gate the mask UI on this so older firmware (which applies loudness to
    /// everything) never shows the selector.
    var firmwareSupportsLoudnessMask: Bool { firmwareWireFormatVersion >= 19 }

    /// True when the firmware ships the crossfeed output-pair mask (wire V20+).
    /// Older firmware crossfeeds a fixed set of outputs, so the pair selector is
    /// hidden and the app leaves the mask alone.
    var firmwareSupportsCrossfeedMask: Bool { firmwareWireFormatVersion >= 20 }

    /// Linkwitz Transform PEQ type (FilterType.linkwitzTransform) shipped in
    /// wire format V22, which repurposes each WireBandParams' reserved bytes as
    /// the `qp` sidecar.  Hidden from the PEQ picker until confirmed so we never
    /// send type 11 (or an 18-byte payload) to firmware that can't parse it.
    var firmwareSupportsLinkwitzTransform: Bool { firmwareWireFormatVersion >= 22 }

    /// Psychoacoustic Bass (cmds 0x30-0x3D) shipped in wire format V23, which
    /// appends WirePsybassParams to the bulk layout.  The whole feature (window
    /// contents + output mask) is gated on this so older firmware never sees it.
    var firmwareSupportsPsybass: Bool { firmwareWireFormatVersion >= 23 }

    /// Subharmonic Synthesizer (cmds 0x10-0x1A) shipped in wire format V29,
    /// which appends WireSubharmParams to the bulk layout.  Both platforms run
    /// it, so unlike the upmixer there is no platform half to the gate.
    var firmwareSupportsSubharm: Bool { firmwareWireFormatVersion >= 29 }

    /// The V30 additions: the third band, selectivity, the ceiling and the pair
    /// link (cmds 0x1B-0x1F, 0x2C-0x2F, 0xA9-0xAE).  `fetchAllParams` only
    /// accepts an exact version match, so in practice this rides with
    /// `firmwareSupportsSubharm`; it is spelled out separately because the
    /// individual GETs STALL on V29 firmware and the UI hides these controls.
    var firmwareSupportsSubharmExtended: Bool { firmwareWireFormatVersion >= 30 }

    /// Tube Modeller (cmds 0x3E/0x3F) shipped in wire format V31, which
    /// appends WireTubeParams to the bulk layout.  Both platforms run it.
    var firmwareSupportsTube: Bool { firmwareWireFormatVersion >= 31 }

    /// Output Limiter (DYN.LIMITER_*) shipped in wire format V32, which
    /// appends WireLimiterParams to the bulk layout.  Both platforms run it.
    var firmwareSupportsLimiter: Bool { firmwareWireFormatVersion >= 32 }

    /// Stereo Upmixer v2 (profiles, sources, module routing) shipped in wire
    /// format V35; the app is a V36 client (strict version match on the bulk
    /// image), so in practice this rides with the bulk read.  RP2350 only: on
    /// RP2040 the commands are not built and the bulk section is zero.
    var firmwareSupportsUpmixer: Bool {
        firmwareWireFormatVersion >= 35 && platformName == "RP2350"
    }

    /// Stereo Spatializer (FX 0xB0-0xBA) shipped in wire format V36 and runs
    /// on both platforms.
    var firmwareSupportsSpatializer: Bool { firmwareWireFormatVersion >= 36 }
    /// PWM output slot type (and the PDM output's removal) arrived with wire V38.
    var firmwareSupportsPWM: Bool { firmwareWireFormatVersion >= 38 }

    /// The upmixer profile whose routes claim outputs at the current input
    /// count, judged from the config rather than the live status so routing
    /// can be set up while parked.
    var upmixRunningProfile: Int? {
        guard firmwareSupportsUpmixer else { return nil }
        return upmix.runningProfile(inputCount: effectiveInputChannels)
    }

    /// Generated channels of the running profile routed to `output` when matrix
    /// `row` is one of that profile's sources: the output then carries those
    /// channels in place of the row while the upmixer runs (v2 spec §6.2).
    func upmixClaims(row: Int, output: Int) -> [Int] {
        guard let p = upmixRunningProfile else { return [] }
        let prof = upmix.profiles[p]
        guard row == prof.srcA || row == prof.srcB else { return [] }
        return (0..<UPMIX_NUM_GEN).filter { prof.routes[$0].outMask & (UInt16(1) << output) != 0 }
    }

    /// An input channel's name, the one the sidebar shows (renamable, stored
    /// on the device).
    func inputChannelName(_ ch: Int) -> String {
        let stored = channelNames.indices.contains(ch) ? channelNames[ch] : "USB \(ch + 1)"
        // The firmware's S/PDIF defaults alternate "SPDIF L" / "SPDIF R" across
        // every input, which reads wrong once a decoded 5.1 stream fills inputs
        // 0-5.  Relabel only those defaults; a name the user chose is kept.
        guard spdifDecodeActive, ch < DECODED_INPUT_CHANNELS,
              let prefix = Self.spdifDefaultNamePrefix(stored) else { return stored }
        return "\(prefix) \(DECODED_CHANNEL_LABELS[ch])"
    }

    /// "SPDIF" or "SPDIF 2" when `name` is a firmware S/PDIF input default
    /// ("SPDIF L", "SPDIF 3 R"), otherwise nil.
    static func spdifDefaultNamePrefix(_ name: String) -> String? {
        guard name.hasSuffix(" L") || name.hasSuffix(" R") else { return nil }
        let prefix = String(name.dropLast(2))
        if prefix == "SPDIF" { return prefix }
        let parts = prefix.split(separator: " ")
        guard parts.count == 2, parts[0] == "SPDIF", let n = Int(parts[1]), (2...4).contains(n) else { return nil }
        return prefix
    }

    /// Notch filter type was added in firmware 1.1.4.  Older firmware won't
    /// recognize the type byte and would reject or misbehave on a FILTER.BAND write.
    /// Defaults to `false` when the version is unknown (pre-connection) so the
    /// UI is conservative — the option becomes available the moment we confirm
    /// a supporting firmware.
    var firmwareSupportsNotch: Bool {
        guard let v = firmwareVersion else { return false }
        return (v.major, v.minor, v.patch) >= (1, 1, 4)
    }

    /// AllPass filter shipped in firmware 1.1.4.  Older firmware won't
    /// recognize the type byte and would reject or misbehave on a FILTER.BAND write.
    /// Defaults to `false` when the version is unknown (pre-connection) so the
    /// UI is conservative — the option becomes available the moment we confirm
    /// a supporting firmware.
    var firmwareSupportsAllPass: Bool {
        guard let v = firmwareVersion else { return false }
        return (v.major, v.minor, v.patch) >= (1, 1, 4)
    }

    /// Per-band bypass shipped in firmware 1.1.4.  Older firmware STALLs the
    /// new opcodes; the bypass byte at offset 3 of EqParamPacket is also the
    /// legacy `reserved` byte, so sending bypass=1 is safe but ignored.
    var firmwareSupportsBandBypass: Bool {
        guard let v = firmwareVersion else { return false }
        return (v.major, v.minor, v.patch) >= (1, 1, 4)
    }

    /// Crossover stage (V11 wire format) shipped alongside crossover_filters_spec.
    /// Tracked via the bulk-transfer format version: firmware that returns a
    /// V11 payload accepts crossover writes at band indices 20..23.  Defaults
    /// to false until we've parsed a bulk reply, so the UI tab can hide itself
    /// on pre-V11 firmware.
    @Published var firmwareSupportsCrossover: Bool = false

    /// Wire band index for the i-th crossover band (0..3 → 20..23).  Single
    /// source of truth so view-model and view code agree about addressing.
    /// Crossover moved to base 20 (XOVER_BAND_BASE) to open a reserved gap at
    /// bands 10..19 for future PEQ-count growth - see firmware config.h.
    static func crossoverWireBand(_ localBand: Int) -> Int { 20 + localBand }
    static let crossoverBandsPerChannel = 4
    static let firstCrossoverWireBand = 20
    @Published var isDeviceConnected: Bool = false

    /// What the live UI fades in on.  Set only after the connect-path fetch
    /// has published the device's full state, so rows, cards and curves
    /// arrive fully formed in one fade instead of reshaping mid-animation as
    /// each fetch lands; cleared with the same animated transaction that
    /// clears the rest on disconnect.  Gating logic (menus, commands) should
    /// keep using `isDeviceConnected`.
    @Published var isDeviceReady: Bool = false
    @Published var availableDevices: [DSPiDevice] = []
    @Published var selectedDevice: DSPiDevice? = nil
    /// Last USB connection error, mirrored from USBDevice so the status dot can
    /// explain a red state instead of leaving the user to guess.
    @Published var connectionError: String? = nil

    /// Snapshot of state at last save/load point for unsaved changes detection
    var savedSnapshot: PresetSnapshot?

    // Platform-aware layout (platformName is set once at connection, safe to read from poll queue).
    // V16 unified channel model: inputs 0..chOut1-1, outputs chOut1..numChannels-1.
    var numChannels: Int { chOut1 + numOutputChannels }   // 6 (RP2040) / 16 (RP2350)
    var numOutputChannels: Int { numOutputSlots * 2 }
    var numOutputSlots: Int { platformName == "RP2040" ? 2 : 4 }
    var anySlotIsI2S: Bool { outputSlotTypes.prefix(numOutputSlots).contains(OUTPUT_TYPE_I2S) }
    /// The firmware refuses NOT_PWM latency options while this holds.
    var anySlotIsPWM: Bool { outputSlotTypes.prefix(numOutputSlots).contains(OUTPUT_TYPE_PWM) }
    private(set) var isOverviewMode: Bool = true
    @Published var activeEqChannel: Int? = nil {
        // Opening a channel page starts its spectrum on its own channel.
        // Re-selecting the same channel (a link refresh) keeps what was checked.
        didSet {
            if let ch = activeEqChannel, ch != oldValue { resetRtaPageSelection(for: ch) }
            if activeEqChannel != oldValue { peqSelection.reset() }
        }
    }

    /// True while an output page shows its XO tab: the graph then shows the
    /// channel without the PEQ band editor, since those bands are not listed.
    @Published var crossoverTabShown = false

    // Live Data
    let meters = DSPMeterModel()
    let telemetry = DeviceTelemetry()
    let outputGainPreview = OutputGainPreview()
    /// Bands selected or hovered on the response graph, shared with the band
    /// list so a row lights up with its dot.  See `PeqGraphEditorView`.
    let peqSelection = PeqGraphSelection()
    /// AppKit readouts that let the band list follow a graph drag without a
    /// SwiftUI update.
    let peqLive = PeqLiveReadouts()

    /// The device's spectrum analyser.  Its own observable, because it
    /// republishes at the poll rate and everything watching the view model
    /// would otherwise redraw with it.  Nothing is polled until a view
    /// subscribes; see `RtaEngine`.
    let rta: RtaEngine

    /// The device's pin map: which GPIOs each function may use and who holds
    /// each one.  The Console keeps no pin rules of its own.
    let pinMap: PinMap

    /// The spectrum channels on the open channel page.  Read through
    /// `rtaSelection`, which also covers the dashboard's stored choice.
    @Published var rtaPageSelection = RtaChannelSelection.none
    /// The open channel page's selection on the side not showing, for when the
    /// user switches back.  Nothing draws it, so it is not published.
    var rtaPageOtherSide: RtaChannelSelection?

    /// Returns true if the matrix output is disabled or muted.
    func isOutputInactive(_ outputIndex: Int) -> Bool {
        !outputEnabled[outputIndex] || outputMuted[outputIndex]
    }

    func isPresetOccupied(_ slot: Int) -> Bool { presetOccupied & (1 << slot) != 0 }

    /// Serializes display config and page SETs against each other - they share
    /// a deferred-outcome tag for the config and page 0, so two in flight at
    /// once could latch onto each other's result.
    let displaySetQueue = DispatchQueue(label: "com.weeblabs.dspi.csDisplaySet")
    /// Latest un-sent display edits, so a burst of live edits collapses to the
    /// value the user actually settled on.
    let displayPendingLock = NSLock()
    var pendingDisplayCfg: CsDisplayCfg?
    var pendingDisplayPages: [Int: CsDisplayPage] = [:]

    let transport: any DeviceTransport
    /// Every FILTER.BAND and FILTER.BAND_BYPASS write goes through this, so a
    /// burst of band edits cannot lose writes to the device's busy slot.
    lazy var bandWriter = BandWriter(transport: transport)
    /// Set while an IR learn holds the device lock (see `csIrLearnArm`).
    let irLearnLock = HeldFlag()
    /// Set while a firmware install holds the device lock.
    let firmwareInstallLock = HeldFlag()
    private var cancellables = Set<AnyCancellable>()
    private var pollTimer: DispatchSourceTimer?
    private let pollQueue = DispatchQueue(label: "com.foxdac.poll", qos: .userInteractive)

    // MARK: - Device Resync

    /// True while a coalesced full-state resync is queued or running, so a
    /// burst of notifications costs one bulk read rather than one each.
    /// Main thread only.
    private var resyncInFlight = false

    /// Set when the queued resync should also rebase the unsaved-changes
    /// baseline - i.e. the device loaded a preset, so its state IS the saved
    /// state and `hasUnsavedChanges` must read false afterwards.
    /// Main thread only.
    private var resyncRebasesSnapshot = false

    /// Uptime before which resync requests are dropped.  Set by the paths that
    /// already refetch everything themselves (our own preset load, factory
    /// reset); the firmware answers those with the same PRESET_LOADED and
    /// BULK_INVALIDATED it sends for an external change, and re-reading 5.9 kB
    /// for state we just read is duplicate work.  Written from whichever queue
    /// runs the load and read on the main thread, hence the lock.
    private var resyncSuppressedUntil: TimeInterval = 0
    private let resyncLock = NSLock()

    /// Suppress notification-driven resyncs for `interval` seconds.  Call this
    /// BEFORE issuing a request whose own completion path refetches state.
    func suppressDeviceResync(for interval: TimeInterval = 3.0) {
        resyncLock.lock()
        resyncSuppressedUntil = max(resyncSuppressedUntil,
                                    ProcessInfo.processInfo.systemUptime + interval)
        resyncLock.unlock()
    }

    private var resyncIsSuppressed: Bool {
        resyncLock.lock()
        defer { resyncLock.unlock() }
        return ProcessInfo.processInfo.systemUptime < resyncSuppressedUntil
    }

    /// Set when a further change arrived while a resync was already running,
    /// so the block we read may already be stale by the time it lands.
    /// Main thread only.
    private var resyncQueuedAgain = false

    /// Re-read the whole parameter block from the device after a change we
    /// cannot mirror from the notification alone.  Coalesced: `delay` gives a
    /// burst (a preset load's PRESET_LOADED + BULK_INVALIDATED pair, or a bound
    /// pot spinning at the notification rate) time to settle into one fetch,
    /// and anything arriving mid-fetch schedules exactly one more afterwards.
    /// Main thread only.
    func scheduleDeviceResync(rebaseSnapshot: Bool = false, delay: TimeInterval = 0.15) {
        // Checked before the flag is recorded: a suppressed request must leave
        // no rebase pending, or the next unrelated resync would rebaseline the
        // unsaved-changes snapshot and quietly hide the user's live edits.
        guard isDeviceConnected, !resyncIsSuppressed else { return }
        if rebaseSnapshot { resyncRebasesSnapshot = true }
        guard !resyncInFlight else { resyncQueuedAgain = true; return }
        resyncInFlight = true

        // A device switch mid-flight must not apply the old unit's parameters
        // to the new one's UI.
        let generation = transport.generation
        pollQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            var fetched = false
            if self.transport.generation == generation, self.isDeviceConnected,
               self.fetchAllParams(markDisconnectedOnFailure: false) {
                _ = self.fetchPresetDirectory()
                self.fetchPresetActive()
                self.fetchInputSources()
                fetched = true
            }

            // Queued after fetchAllParams so its main.async writes have landed
            // by the time captureSnapshot() runs - FIFO on the main queue
            // guarantees it, same as the preset-load path.
            DispatchQueue.main.async {
                self.resyncInFlight = false
                guard self.transport.generation == generation else {
                    self.resyncQueuedAgain = false
                    self.resyncRebasesSnapshot = false
                    return
                }
                // Rebase only once the reads have caught up: a snapshot taken
                // from a block we already know is stale is not the saved state.
                if fetched && self.resyncRebasesSnapshot && !self.resyncQueuedAgain {
                    self.resyncRebasesSnapshot = false
                    self.updateSavedSnapshot()
                }
                if self.resyncQueuedAgain {
                    self.resyncQueuedAgain = false
                    self.scheduleDeviceResync(delay: delay)
                }
            }
        }
    }

    /// Bumped by every NOTIFY_EVT_INPUT_SOURCES, so a GET that was in flight when
    /// one arrived drops its older answer.  Guarded by the lock.
    private var inputSourcesEventCount: UInt64 = 0
    private let inputSourcesLock = NSLock()

    /// Read INPUT.SOURCES.  Firmware without it (VC_ERR_UNKNOWN, or absent from
    /// SYS.PAGE_COMMANDS) leaves the masks nil, and the picker uses its own rules.
    func fetchInputSources() {
        let generation = transport.generation
        inputSourcesLock.lock(); let events = inputSourcesEventCount; inputSourcesLock.unlock()
        let masks = transport.implements(VC.INPUT.SOURCES, set: false) == false ? nil
            : transport.getData(VC.INPUT.SOURCES, length: UInt16(InputSourceMasks.replyLength))
                .flatMap(InputSourceMasks.init(reply:))
        DispatchQueue.main.async {
            self.inputSourcesLock.lock(); let superseded = self.inputSourcesEventCount != events
            self.inputSourcesLock.unlock()
            guard !superseded, self.transport.generation == generation,
                  self.deviceInputSourceMasks != masks else { return }
            self.deviceInputSourceMasks = masks
        }
    }

    /// NOTIFY_EVT_INPUT_SOURCES: bytes 4 to 7 are the INPUT.SOURCES reply.  Main thread.
    func applyInputSourcesEvent(_ packet: Data) {
        guard let masks = InputSourceMasks(notification: packet) else { return }
        inputSourcesLock.lock(); inputSourcesEventCount &+= 1; inputSourcesLock.unlock()
        if deviceInputSourceMasks != masks { deviceInputSourceMasks = masks }
    }

    /// Reports the host-selected USB output channel count from CoreAudio, which
    /// survives the device idling to USB alt 0.  Drives `hostConfiguredInputChannels`.
    private let hostAudioFormatMonitor = HostAudioFormatMonitor()

    init(transport: any DeviceTransport = AppState.shared.usb) {
        self.transport = transport
        self.rta = RtaEngine(transport: transport)
        self.pinMap = PinMap(transport: transport)

        // Initialize Default Data (V16 unified model: inputs 0..chOut1-1 are
        // first-class EQ channels; outputs chOut1..numChannels-1 add crossover).
        // platformName is empty at init, so chOut1 defaults to the RP2350 base
        // (8); fetchAllParams repopulates once the device platform is known.
        for ch in 0..<chOut1 {
            channelData[ch] = Array(repeating: FilterParams(), count: 10)
            channelVisibility[ch] = true
        }
        for outputIdx in 0..<WIRE_MAX_OUTPUT_CHANNELS {
            let eqCh = eqChannel(forOutput: outputIdx)
            channelData[eqCh] = Array(repeating: FilterParams(), count: 10)
            // Crossover bands default to FLAT (= bypassed) per spec §7.
            xoverData[eqCh] = Array(repeating:
                FilterParams(type: .flat, freq: 1000, q: 0.707, gain: 0), count: 4)
            channelVisibility[eqCh] = outputEnabled[outputIdx]
        }

        // Clean up legacy UserDefaults key
        UserDefaults.standard.removeObject(forKey: "outputNames")

        recomputeAllMagnitudes()

        // Mirror change notifications back into UI, except the echoes of our
        // own writes: those already updated local state synchronously at the
        // setter call site (e.g. setChannelName, setUserVolume), and applying
        // the stale echo would clobber an in-flight edit.  "Ours" is decided
        // by the session the transport attributes the change to, not by the
        // firmware's source byte: on USB every HOST_SET is ours, but through
        // a DSPi Link hub a HOST_SET may be another client's write, which we
        // must apply like a knob turn or the OS volume slider (PARAM_SRC_UAC1).
        // Origin 0 is unattributed and never ours.
        AppState.shared.interruptMonitor.onParamChanged = { [weak self] offset, size, source, origin, payload in
            guard let self = self, !self.transport.isOwnWrite(origin: origin) else { return }
            self.applyNotifiedParamChange(offset: offset, size: size, payload: payload)
        }

        // The host switched USB input format — update the live active input
        // count so the sidebar / matrix relayout to the new channel count.
        AppState.shared.interruptMonitor.onInputFormatChanged = { [weak self] channels in
            guard let self = self else { return }
            let clamped = max(BASE_MATRIX_INPUTS, min(channels, self.chOut1))
            if self.activeInputChannels != clamped {
                self.activeInputChannels = clamped
                // The channel set changed, so re-derive which curves are shown -
                // otherwise inputs that just became active would stay hidden.
                self.resetDefaultVisibility()
            }
        }

        // Authoritative input-channel count from the host's selected USB audio
        // format (CoreAudio).  Unlike the device report above, this stays correct
        // while the host idles the streaming interface to alt 0, so it drives the
        // strip layout via effectiveInputChannels.  nil = DSPi not resolvable in
        // CoreAudio; layout then falls back to activeInputChannels.
        hostAudioFormatMonitor.onChannelCountChanged = { [weak self] channels in
            guard let self = self else { return }
            if self.hostConfiguredInputChannels != channels {
                self.hostConfiguredInputChannels = channels
                self.resetDefaultVisibility()
            }
        }
        hostAudioFormatMonitor.start()

        // Siggen state pushes (start / stop / completion / reconfigure).
        // The 8-byte event carries state+reason+type+channel; mirror those
        // immediately for a snappy transport UI, then refresh the full
        // status (elapsed / cycles / freq) off the main thread.
        AppState.shared.interruptMonitor.onSiggenState = { [weak self] state, reason, signalType, channel in
            guard let self = self else { return }
            self.siggenStatus.state = state
            self.siggenStatus.stopReason = reason
            self.siggenStatus.signalType = signalType
            self.siggenStatus.activeChannel = channel
            self.pollQueue.async { self.fetchSiggenStatus() }
        }

        // Analyser configuration announcements: our own echo confirms a push,
        // anyone else's means another console now drives the analyser.
        AppState.shared.interruptMonitor.onRtaConfig = { [weak self] config, _, origin in
            self?.rta.deviceAnnounced(config, origin: origin)
        }

        // ADAT stream state pushes (start / stop / rate-policy auto-suspend or
        // resume).  The 8-byte event carries enabled+active+pin; mirror those
        // immediately for a snappy Outputs-page status row, then refresh the
        // full AdatStatus (resync / slip counts) off the main thread.
        AppState.shared.interruptMonitor.onAdatState = { [weak self] enabled, active, pin in
            guard let self = self else { return }
            self.adatEnabled = enabled
            self.adatStatus.enabled = enabled
            self.adatStatus.active = active
            if pin != 0 {
                self.adatPin = pin
                self.adatStatus.pin = pin
            }
            self.pollQueue.async { self.fetchAdatStatus() }
        }

        // I2S clock-slave lock-state pushes (ACQUIRING / RELOCKING / INACTIVE /
        // LOCKED).  The 9-byte event carries state + detected rate; mirror those
        // immediately for a snappy I2S settings-page indicator, then refresh the
        // full 16-byte status (lock/loss counts, measured Hz) off the main thread.
        AppState.shared.interruptMonitor.onI2sSlaveState = { [weak self] state, detectedRate in
            guard let self = self else { return }
            self.i2sClockModeSupported = true
            self.i2sSlaveStatus.state = state
            self.i2sSlaveStatus.detectedRate = detectedRate
            self.pollQueue.async { self.fetchI2SSlaveStatus() }
        }

        // ADAT input lock-state pushes (INACTIVE / ACQUIRING / SYNCING / LOCKED /
        // RELOCKING).  The 10-byte event carries state + detected rate + live
        // clock mode; mirror those immediately for a snappy ADAT settings-page
        // indicator, then refresh the full 20-byte status off the main thread.
        AppState.shared.interruptMonitor.onAdatInputState = { [weak self] state, detectedRate, clockMode in
            guard let self = self else { return }
            self.adatInputStatus.state = state
            self.adatInputStatus.detectedRate = detectedRate
            self.adatInputStatus.clockMode = clockMode
            self.adatInputClockMode = clockMode
            self.pollQueue.async { self.fetchAdatInputStatus() }
        }

        AppState.shared.interruptMonitor.onInputSourceName = { [weak self] source, name in
            guard let self = self, self.inputSourceNames.indices.contains(source) else { return }
            if self.inputSourceNames[source] != name { self.inputSourceNames[source] = name }
        }

        AppState.shared.interruptMonitor.onDeviceName = { [weak self] name in
            guard let self = self, self.deviceNameSupported else { return }
            if self.deviceName != name { self.deviceName = name }
        }

        // Auxiliary-output pushes (caps v18).  Every state or level change is
        // announced, whoever made it, and the 9-byte event carries both values,
        // so this needs no read-back at all - which matters because a panel
        // button switching a relay must show up here without polling.
        AppState.shared.interruptMonitor.onCsAux = { [weak self] slot, state, level, _ in
            guard let self = self, slot < UInt8(CS_MAX_BINDINGS) else { return }
            let i = Int(slot)
            if self.csAuxState[i] != state { self.csAuxState[i] = state }
            if self.csAuxLevel[i] != level { self.csAuxLevel[i] = level }
        }

        // The device loaded a preset without us asking - an IR button or macro
        // bound to PRESET_RELOAD, a control-surface encoder, a preset load over
        // UART/I2C, or a second host.  Follow the active slot immediately; the
        // BULK_INVALIDATED that always follows does the actual refetch, and the
        // rebase flag makes it re-baseline the unsaved-changes snapshot so the
        // freshly loaded preset doesn't read as dirty.
        AppState.shared.interruptMonitor.onPresetLoaded = { [weak self] slot in
            guard let self = self else { return }
            if self.activePresetSlot != Int(slot) { self.activePresetSlot = Int(slot) }
            self.scheduleDeviceResync(rebaseSnapshot: true)
        }

        // The device declared the whole parameter block stale (preset load,
        // factory reset, another host's bulk write).  The per-parameter events
        // are suppressed inside that bracket, so a full re-read is the only way
        // to learn what changed.
        AppState.shared.interruptMonitor.onBulkInvalidated = { [weak self] source in
            self?.scheduleDeviceResync()
            // Also the synthetic one a Link RESYNC raises: a board that
            // rebooted behind a hub restarts its pin generation at 0, so the
            // pin map is re-read whatever the counter says.
            self?.refreshPinMap(force: true)
            // A preset load or bulk apply validates its pins as a unit and may
            // have replaced some.  Not for the synthetic RESYNC (source 0).
            if source != 0 {
                DispatchQueue.global(qos: .utility).async { self?.reportPinSubstitutions() }
            }
        }

        // The device's pin map moved (a pin SET, an enable, a deferred apply,
        // a preset load, another host).  The store skips the sweep when its
        // cache is already at this generation.
        // Views read the pin map through the view model; a pin map change is
        // rare, so redrawing the view model's observers is cheap enough.
        pinMap.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // S/PDIF bitstream pushes (a stream starting, stopping, or decode
        // switching on or off).  The four state bytes are applied at once so
        // the badge and the 2/6 input layout follow; the layout and codec
        // bytes come from a status read.  A raw DTS CD that starts from PCM
        // reads "other, muted" for about one frame before it is confirmed, so
        // that state alone is not shown - the read a moment later settles it.
        AppState.shared.interruptMonitor.onSpdifFormat = { [weak self] format, dataType, muted, flags in
            guard let self else { return }
            let probing = format == SPDIF_FORMAT_OTHER && muted && !self.bitstreamStatus.isBitstream
            if !probing {
                var s = self.bitstreamStatus
                s.apply(format: format, dataType: dataType, muted: muted, flags: flags)
                self.publishBitstreamStatus(s)
            }
            self.pollQueue.asyncAfter(deadline: .now() + (probing ? 0.05 : 0)) { self.fetchBitstreamStatus() }
        }

        AppState.shared.interruptMonitor.onInputSources = { [weak self] packet in
            self?.applyInputSourcesEvent(packet)
        }

        AppState.shared.interruptMonitor.onPinMapChanged = { [weak self] generation in
            guard let self, self.pinMap.snapshot.pinGeneration != generation else { return }
            self.refreshPinMap()
        }

        // A refused write leaves the optimistic UI state wrong; re-read the
        // device so every control shows what it really holds.
        DeviceRefusal.notice.refusals
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleDeviceResync() }
            .store(in: &cancellables)

        // A legacy board publishes only its protocol state, never "connected".
        transport.deviceProtocolPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                let legacy: FirmwareVersion? = { if case .legacy(let v) = state { return v } else { return nil } }()
                if self.legacyFirmwareVersion != legacy { self.legacyFirmwareVersion = legacy }
            }
            .store(in: &cancellables)

        // 1. Subscribe to USB connection changes AND Trigger Fetch
        transport.isConnectedPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] connected in
                // One animated transaction for the whole connection change:
                // everything the console shows or hides - rows, cards,
                // curves, preset state - fades together.  Views animating
                // only on `isDeviceConnected` missed the collateral state
                // cleared below, and anything keyed to it vanished between
                // frames instead of fading.
                withAnimation(.easeInOut(duration: 0.3)) {
                    self?.isDeviceConnected = connected
                    if !connected {
                        self?.isDeviceReady = false
                        // A reconnect publishes isDeviceConnected before the
                        // platform read lands, so a kept version would be
                        // reported as the new device's - the firmware
                        // installer's verify step read the pre-flash one.
                        self?.firmwareVersion = nil
                        self?.savedSnapshot = nil
                        self?.siggenStatus = SiggenStatus()
                        self?.presetOccupied = 0
                        self?.presetNames = Array(repeating: "", count: 10)
                        self?.activePresetSlot = 0
                        // Otherwise the next device inherits a 6-input layout
                        // and stream badge until its own reads land.
                        self?.bitstreamStatus = SpdifBitstreamStatus()
                        self?.decodeConfigSupported = false
                    }
                }
                // Pin answers describe one connection; the next starts empty.
                self?.pinMap.reset()
                if !connected {
                    AppState.shared.interruptMonitor.stop()
                    self?.rta.deviceDisconnected()
                }
                if connected {
                    AppState.shared.interruptMonitor.start()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        self?.updateSelection(to: nil)
                    }
                    self?.pollQueue.asyncAfter(deadline: .now() + 0.1) {
                        self?.fetchAll(afterConnect: true)
                    }
                }
            }
            .store(in: &cancellables)

        // Forward device list and selection from USBDevice
        transport.availableDevicesPublisher
            .receive(on: RunLoop.main)
            .assign(to: &$availableDevices)

        transport.selectedDevicePublisher
            .receive(on: RunLoop.main)
            .assign(to: &$selectedDevice)

        transport.errorMessagePublisher
            .receive(on: RunLoop.main)
            .assign(to: &$connectionError)

        // Keep the CoreAudio format monitor pinned to the selected unit so a
        // multi-device setup doesn't report another DSPi's host format.
        transport.selectedDevicePublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] device in
                self?.hostAudioFormatMonitor.setPreferredSerial(device?.serial)
                // Input pair links are an app-side preference, so they follow
                // the unit by serial rather than living in the preset.
                self?.restoreInputPairLinks(forSerial: device?.serial)
            }
            .store(in: &cancellables)

        // 2. Start Polling Timer (Every 60ms) on background queue
        let timer = DispatchSource.makeTimerSource(queue: pollQueue)
        timer.schedule(deadline: .now(), repeating: 0.06)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.isDeviceConnected else { return }
            self.fetchStatus()
            // Upmix telemetry only while its window is open (~16 Hz, within the
            // spec's 5-20 Hz guidance); skipped everywhere else to avoid the I/O.
            if self.upmix.statusPolling && self.firmwareSupportsUpmixer {
                self.fetchUpmixStatus()
            }
            // Spectrum analyser frames, only while a view is watching.  It
            // shares this timer rather than running one of its own so all
            // vendor traffic stays on one queue in one order, and because
            // 60 ms is already a faster cadence than the device refreshes a
            // channel at.
            if self.rta.isWatching { self.rta.tick() }
            // Limiter meter while its icon is on screen and any limiter is on.
            if self.limiter.watchers > 0 && self.firmwareSupportsLimiter {
                self.pollLimiter(meter: self.limiter.anyEnabled)
            }
        }
        timer.resume()
        pollTimer = timer

        // Initial Connect attempt
        transport.reconnect()
    }

    /// Pill states as they were on the dashboard, stashed when a channel page
    /// takes the graph over to its single curve and handed back when the user
    /// returns.  nil means "no snapshot to restore" - fall back to the defaults.
    var savedOverviewVisibility: [Int: Bool]?

    /// Select an input channel for editing (unified EQ channel index 0..chOut1-1),
    /// or pass nil for the overview.  Opening a channel page solos its curve;
    /// leaving one restores whatever the user had shown or hidden on the
    /// dashboard, rather than re-deriving the defaults.
    func updateSelection(to inputChannel: Int?) {
        withAnimation(.easeInOut(duration: 0.2)) {
            if let ch = inputChannel {
                // Only snapshot on the way in from the dashboard: hopping
                // between channel pages must not capture a soloed state.
                if isOverviewMode { savedOverviewVisibility = channelVisibility }
                isOverviewMode = false
                activeEqChannel = ch
                // Selecting half of a linked input pair shows both curves
                // together (and the right pane stays on the clicked channel).
                let partner = linkedPartner(of: ch)
                for eqCh in 0..<numChannels {
                    channelVisibility[eqCh] = (eqCh == ch || eqCh == partner)
                }
            } else {
                isOverviewMode = true
                activeEqChannel = nil
                restoreOverviewVisibility()
            }
        }
    }

    /// Re-runs the current selection's graph-visibility logic.  Called after a
    /// pair's link changes so the graph reflects whether both of its curves
    /// should be drawn together.  No-op outside an input selection.
    func refreshLinkedVisibility() {
        guard let ch = activeEqChannel, ch < chOut1 else { return }
        updateSelection(to: ch)
    }

    func updateSelectionToOutput(_ outputIdx: Int) {
        let eqCh = eqChannel(forOutput: outputIdx)
        if isOverviewMode { savedOverviewVisibility = channelVisibility }
        isOverviewMode = false
        activeEqChannel = eqCh
        withAnimation(.easeInOut(duration: 0.2)) {
            for c in 0..<numChannels {
                channelVisibility[c] = (c == eqCh)
            }
        }
    }

    /// Hand the dashboard back its pills, or derive the defaults if the channel
    /// set has changed since the snapshot was taken.
    private func restoreOverviewVisibility() {
        if let saved = savedOverviewVisibility {
            channelVisibility = saved
            savedOverviewVisibility = nil
        } else {
            applyDefaultVisibility()
        }
    }

    /// Curve-visibility defaults: every active input plus every enabled output.
    /// Called when the channel set itself changes (host format switch, device
    /// data arriving); any dashboard snapshot is stale at that point, and a
    /// channel page keeps its soloed curve until the user leaves it.
    func resetDefaultVisibility() {
        savedOverviewVisibility = nil
        guard isOverviewMode else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            applyDefaultVisibility()
        }
    }

    private func applyDefaultVisibility() {
        for eqCh in 0..<numChannels { channelVisibility[eqCh] = false }
        for i in 0..<effectiveInputChannels { channelVisibility[i] = true }
        for outputIdx in 0..<numOutputChannels {
            channelVisibility[eqChannel(forOutput: outputIdx)] = outputEnabled[outputIdx]
        }
    }

    // MARK: - Magnitude / Phase Cache
    @Published var cachedMagnitudes: [Int: [Double]] = [:]
    @Published var cachedPhases: [Int: [Double]] = [:]
    @Published var cachedPhasesUnwrapped: [Int: [Double]] = [:]

    func recomputeMagnitudes(for eqChannel: Int) {
        let peqFilters = channelData[eqChannel] ?? []
        // Crossover is an output-only feature (channels >= chOut1).
        let xoverFilters = (eqChannel >= chOut1) ? (xoverData[eqChannel] ?? []) : []
        let allFilters = peqFilters + xoverFilters
        let isBypassed = bypass && (eqChannel < BASE_MATRIX_INPUTS)
        var results = [Double]()
        var phases = [Double]()
        results.reserveCapacity(201)
        phases.reserveCapacity(201)
        let logMin = log10(Float(10.0)), logMax = log10(Float(20000.0))
        for i in 0...200 {
            let freq = pow(10, logMin + Float(i) / 200.0 * (logMax - logMin))
            results.append(Double(isBypassed ? 0 : DSPMath.responseAt(freq: freq, filters: allFilters)))
            phases.append(Double(isBypassed ? 0 : DSPMath.phaseAt(freq: freq, filters: allFilters)))
        }
        cachedMagnitudes[eqChannel] = results
        cachedPhases[eqChannel] = phases
        cachedPhasesUnwrapped[eqChannel] = DSPMath.unwrapPhase(phases)
    }

    func recomputeAllMagnitudes() {
        for eqCh in 0..<numChannels { recomputeMagnitudes(for: eqCh) }
    }

    // MARK: - Unsaved Changes Detection

    func captureSnapshot() -> PresetSnapshot {
        PresetSnapshot(
            preampDB: preampDB,
            masterVolumeDB: masterVolumeDB,
            masterVolumeMode: presetMasterVolumeMode,
            outputConfigMode: presetOutputConfigMode,
            platformName: platformName,
            bypass: bypass,
            loudnessEnabled: loudnessEnabled,
            loudnessOutputMask: loudness.outputMask,
            loudnessRefSPL: loudness.refSPL,
            loudnessIntensity: loudness.intensity,
            loudnessTreble: loudness.trebleEnabled,
            crossfeedEnabled: crossfeedEnabled,
            crossfeedPreset: crossfeed.preset,
            crossfeedFreq: crossfeed.freq,
            crossfeedFeed: crossfeed.feed,
            crossfeedITD: crossfeed.itd,
            crossfeedOutputMask: crossfeed.outputMask,
            psybassEnabled: psybassEnabled,
            psybassOutputMask: psybass.outputMask,
            psybassCutoffHz: psybass.cutoffHz,
            psybassHarmonicsDB: psybass.harmonicsDB,
            psybassDriveDB: psybass.driveDB,
            psybassCharacterPct: psybass.characterPct,
            psybassOriginalDB: psybass.originalDB,
            subharmEnabled: subharmEnabled,
            subharmOutputMask: subharm.outputMask,
            subharmLowDB: subharm.lowDB,
            subharmHighDB: subharm.highDB,
            subharmTopDB: subharm.topDB,
            subharmBoostDB: subharm.boostDB,
            subharmSelectMode: subharm.selectMode,
            subharmSelectDepthPct: subharm.selectDepthPct,
            subharmSelectHoldMs: subharm.selectHoldMs,
            subharmCeilingDB: subharm.ceilingDB,
            subharmLinkPairs: subharm.linkPairs,
            tubeEnabled: tubeEnabled,
            tubeOutputMask: tube.outputMask,
            tubeType: tube.type,
            tubeDriveDB: tube.driveDB,
            tubeBiasPct: tube.biasPct,
            tubeAsymDB: tube.asymDB,
            tubeHardnessPct: tube.hardnessPct,
            tubeSagPct: tube.sagPct,
            tubeRectifier: tube.rectifier,
            tubeXfmrEnabled: tube.xfmrEnabled,
            tubeXfmrDamping: tube.xfmrDamping,
            tubeXfmrResHz: tube.xfmrResHz,
            tubeMixPct: tube.mixPct,
            tubeTrimDB: tube.trimDB,
            limiterOutputs: limiter.outputs,
            decodeConfig: decodeConfig,
            upmixProfiles: upmix.profiles,
            spatial: spatial.config(enabled: spatialEnabled),
            levellerEnabled: levellerEnabled,
            levellerAmount: leveller.amount,
            levellerSpeed: leveller.speed,
            levellerMaxGainDB: leveller.maxGainDB,
            levellerLookahead: leveller.lookahead,
            levellerGateDB: leveller.gateDB,
            levellerDetectorMask: leveller.detectorMask,
            levellerApplyMask: leveller.applyMask,
            channelDelays: channelDelays,
            matrixRouting: matrixRouting,
            matrixGain: matrixGain,
            matrixInvert: matrixInvert,
            outputEnabled: outputEnabled,
            outputMuted: outputMuted,
            outputGainDB: outputGainDB,
            outputDelayMS: outputDelayMS,
            channelFilters: channelData.mapValues { $0.map { SnapshotFilterParams(from: $0) } },
            crossoverFilters: xoverData.mapValues { $0.map { SnapshotFilterParams(from: $0) } },
            channelNames: channelNames,
            // Output configuration is captured unconditionally; PresetSnapshot.diff
            // gates the comparison on outputConfigMode so it only contributes to
            // preset dirtiness in WITH_PRESET mode (the master-volume pattern).
            outputPins: outputPins,
            outputSlotTypes: outputSlotTypes,
            i2sBckPin: i2sBckPin,
            mckEnabled: mckEnabled,
            mckPin: mckPin,
            mckMultiplier: mckMultiplier,
            spdifRxPin: spdifRxPin,
            spdifRxPinsExt: multiSpdifSupported ? spdifRxPinsExt : nil,
            spdifRxEnabled: inputSourceSupported ? spdifRxEnabled : nil,
            spdifRxCount: multiSpdifSupported ? spdifRxCount : nil,
            i2sInputEnabled: i2sInputSupported ? i2sInputEnabled : nil,
            inputSource: inputSourceSupported ? inputSource : nil,
            i2sRxPins: i2sInputSupported ? Array(i2sRxPins.prefix(i2sMaxPairs)) : nil,
            i2sInputChannels: i2sInputSupported ? i2sInputChannels : nil,
            i2sInputRate: i2sInputSupported ? i2sInputRateHz : nil,
            i2sClockMode: i2sClockModeSupported ? i2sClockMode : nil,
            lgSoundSyncEnabled: lgSoundSyncSupported ? lgSoundSyncEnabled : nil,
            adatEnabled: adatSupported ? adatEnabled : nil,
            adatPin: adatSupported ? adatPin : nil,
            adatInputEnabled: adatInputSupported ? adatInputEnabled : nil,
            adatInputPin: adatInputSupported ? adatInputPin : nil,
            adatInputClockMode: adatInputSupported ? adatInputClockMode : nil
        )
    }

    func updateSavedSnapshot() {
        savedSnapshot = captureSnapshot()
    }

    var hasUnsavedChanges: Bool {
        // Route through computeDiff so the gating matches the alert text exactly:
        // master volume only counts when both snapshots have it (i.e. when the
        // current/baseline modes were WITH_PRESET).  Plain Equatable on
        // PresetSnapshot would say nil != Float and falsely report dirty after
        // a master-volume-mode flip even though no preset-persistent state
        // actually changed.
        guard savedSnapshot != nil else { return false }
        return !computeDiff().changes.isEmpty
    }

    func computeDiff() -> PresetDiff {
        guard let saved = savedSnapshot else { return PresetDiff(changes: []) }
        return PresetSnapshot.diff(from: saved, to: captureSnapshot(), channelNames: channelNames,
                                   sourceTitle: inputSourceTitle)
    }

    func switchToDevice(_ device: DSPiDevice) {
        // Picking the selected device again while it is not connected is a
        // retry: a remote whose pairing was cancelled reconnects, a local
        // board is rescanned.
        //
        // DSPiDevice compares by serial, so the same board over another route
        // (USB, a hub, a bridge) needs its own test.  Its state lives on the
        // board, so switching route loses nothing and skips the prompts below.
        if device == selectedDevice, device.routeID != selectedDevice?.routeID {
            transport.selectDevice(device)
            return
        }
        guard device != selectedDevice || !isDeviceConnected else { return }

        // Pending Settings changes (staged global parameters, unflashed output
        // config) belong to the current device and are discarded on switch -
        // SettingsSaveCoordinator resets when the selected serial changes.
        // Warn so the user can cancel and save first.
        if isDeviceConnected && SettingsSaveCoordinator.shared.hasPendingChanges {
            let alert = NSAlert()
            alert.messageText = "Unsaved Settings Changes"
            alert.informativeText = "Settings has pending changes for the current device that have not been saved. Switching devices will discard them."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Discard and Switch")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        if isDeviceConnected && hasUnsavedChanges {
            let diff = computeDiff()
            let action = PresetAlerts.showUnsavedChangesAlert(diff: diff)
            switch action {
            case .save:
                // Read on the main thread, before the save moves off it.
                let slot = activePresetSlot
                DispatchQueue.global(qos: .userInitiated).async {
                    if self.presetNames[slot].isEmpty {
                        self.setPresetName(slot: slot, name: "Preset \(slot + 1)")
                    }
                    let saveStatus = self.savePreset(slot: slot, activeSlot: slot)
                    guard saveStatus == PRESET_OK else {
                        DispatchQueue.main.async {
                            let alert = NSAlert()
                            alert.messageText = "Save Failed"
                            alert.informativeText = "Failed to save preset (\(presetFailureText(saveStatus))). Device switch aborted."
                            alert.alertStyle = .warning
                            alert.addButton(withTitle: "OK")
                            alert.runModal()
                        }
                        return
                    }
                    self.savedSnapshot = nil
                    self.transport.selectDevice(device)
                }
            case .discard:
                savedSnapshot = nil
                transport.selectDevice(device)
            case .cancel:
                return
            }
        } else {
            savedSnapshot = nil
            transport.selectDevice(device)
        }
    }

    // MARK: - Channel Clipboard

    struct ChannelClipboard {
        let filters: [FilterParams]
        /// Crossover bank, nil when the source was an input (inputs have none).
        let crossover: [FilterParams]?
        let outputGainDB: Float?
        let outputDelayMS: Float?
        let outputMuted: Bool?
        let sourceName: String
    }

    var channelClipboard: ChannelClipboard? = nil

    func copyChannelParams(eqChannel: Int, name: String) {
        let filters = channelData[eqChannel] ?? []
        if eqChannel >= chOut1 {
            let outIdx = eqChannel - chOut1
            channelClipboard = ChannelClipboard(
                filters: filters,
                crossover: xoverData[eqChannel] ?? [],
                outputGainDB: outputGainDB[outIdx],
                outputDelayMS: outputDelayMS[outIdx],
                outputMuted: outputMuted[outIdx],
                sourceName: name
            )
        } else {
            channelClipboard = ChannelClipboard(
                filters: filters, crossover: nil,
                outputGainDB: nil, outputDelayMS: nil, outputMuted: nil,
                sourceName: name
            )
        }
    }

    func pasteChannelParams(eqChannel: Int) {
        guard let cb = channelClipboard else { return }
        // A linked pair mirrors every other filter edit (the FilterListView
        // callbacks do it per band), so a paste has to mirror too or the two
        // channels drift apart.
        let mirror = linkedPartner(of: eqChannel)
        for (i, filter) in cb.filters.prefix(10).enumerated() {
            setFilter(ch: eqChannel, band: i, p: filter)
            if let m = mirror { setFilter(ch: m, band: i, p: filter) }
        }
        for i in cb.filters.count..<10 {
            setFilter(ch: eqChannel, band: i, p: FilterParams())
            if let m = mirror { setFilter(ch: m, band: i, p: FilterParams()) }
        }
        if eqChannel >= chOut1 {
            let outIdx = eqChannel - chOut1
            // Crossover is output-only, so it travels only between outputs.
            // A clipboard taken from an input carries none, and the
            // destination's bank is left alone rather than cleared.
            if let xover = cb.crossover {
                for (i, band) in xover.prefix(DSPViewModel.crossoverBandsPerChannel).enumerated() {
                    setCrossoverBand(ch: eqChannel, localBand: i, p: band)
                }
            }
            if let gain = cb.outputGainDB { setOutputGain(output: outIdx, db: gain) }
            if let delay = cb.outputDelayMS { setOutputDelay(output: outIdx, ms: delay) }
            if let muted = cb.outputMuted { setOutputMute(output: outIdx, muted: muted) }
        }
    }

    static func defaultChannelNames(for platform: String) -> [String] {
        return defaultChannelNames(for: platform, slotTypes: [0, 0, 0, 0])
    }

    /// Default channel names for the V16 unified model: inputs first, then
    /// outputs.  Matches firmware get_default_channel_name(): inputs are
    /// "USB L"/"USB R" then "USB 3".."USB 8"; outputs are "<type> N L/R".
    /// Returns one entry per channel for the platform.
    static func defaultChannelNames(for platform: String, slotTypes: [UInt8]) -> [String] {
        let inputCount = platform == "RP2040" ? BASE_MATRIX_INPUTS : MAX_MATRIX_INPUTS
        var names: [String] = []
        // Inputs 0..inputCount-1
        for ch in 0..<inputCount {
            switch ch {
            case 0:  names.append("USB L")
            case 1:  names.append("USB R")
            default: names.append("USB \(ch + 1)")
            }
        }
        names += MatrixOutput.visible(for: platform, slotTypes: slotTypes).map(\.name)
        return names
    }
}
