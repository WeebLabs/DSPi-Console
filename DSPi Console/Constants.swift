import Foundation

// MARK: - USB Request Constants

// EQ / Preamp / Bypass / Delay
// 0x52 was the deprecated synchronous REQ_LOAD_PARAMS; repurposed as the
// device-global output-config save (see REQ_SAVE_OUTPUT_CONFIG below).
// Device-global input source names (wValue = source ID, 32-byte name).
// Firmware before them answers the GET with the 4-byte legacy gain, which is
// how support is detected; never SET on such firmware.
let INPUT_SOURCE_NAME_LEN: Int = 32
let INPUT_SOURCE_NAME_SLOTS: Int = 8
// Device-global board name (wValue 0, 32-byte name).  Probe the GET on its own:
// older firmware STALLs it or answers with the 1-byte legacy mute, and must
// never receive the SET.
let DEVICE_NAME_LEN: Int = 32
// Loudness output mask (V19): 2 bytes uint16 LE, bit k = output channel k
/// Factory-default loudness output mask (all outputs compensated).
let LOUDNESS_DEFAULT_OUTPUT_MASK: UInt16 = 0xFFFF
// Tone (V40): three f32 dB values and a uint16 LE output mask, bit k = output k
let TONE_RANGE_DB: ClosedRange<Float> = -12...12
/// Factory-default tone output mask (every output).
let TONE_DEFAULT_OUTPUT_MASK: UInt16 = 0xFFFF
// Crossfeed output-pair mask (V20): 1 byte, bit p = run crossfeed on output pair p
// (outputs 2p / 2p+1).  Filter settings stay global; the mask only selects pairs.
/// Factory-default crossfeed output-pair mask (pair 1 only, i.e. outputs 0/1).
let CROSSFEED_DEFAULT_OUTPUT_MASK: UInt8 = 0x01

// Psychoacoustic Bass ("psybass", V23): missing-fundamental bass enhancement.
// One global parameter set applied per output channel selected by a 16-bit mask,
// exactly like loudness.  Value SETs take a 4-byte LE float; enable is 1 byte and
// the mask is 2 bytes LE uint16.  The firmware clamps every value to its range.
/// Factory-default psybass output mask (all outputs).  A typical setup masks off
/// subwoofer and full-range outputs, since synthesizing harmonics on a channel
/// that can reproduce real bass is counterproductive.
let PSYBASS_DEFAULT_OUTPUT_MASK: UInt16 = 0xFFFF

// Spectrum analyser (RTA / FFT).  One FFT engine on the device, pointed at any
// set of channels on either the input side (after the per-input PEQ, before the
// matrix) or the output side (after gain and delay, exactly what the slot
// transmits).  It transforms one channel per frame and rotates through the
// selected set, so selecting more channels costs no CPU - it only lengthens the
// interval between refreshes of any one channel.
//
// Entirely transient: off at boot, absent from presets and from the bulk wire
// format, and it switches itself off RTA_IDLE_TIMEOUT_MS after the last read.
// That is why the feature is gated on a successful GET_CAPS rather than on a
// wire-format version - there is no wire-format change to gate on.
// See Documentation/Features/spectrum_analyser_spec.md in the firmware repo.

let RTA_CFG_VERSION: UInt8 = 3
/// Wire sizes.  Fixed for the life of the config version; a short read means
/// firmware that predates the analyser and is treated as "unsupported".
let RTA_CONFIG_SIZE: Int      = 12
let RTA_CAPS_SIZE: Int        = 16
let RTA_BAND_FRAME_SIZE: Int  = 82
let RTA_STATUS_SIZE: Int      = 24
let RTA_BIN_HEADER_SIZE: Int  = 16
/// Third-octave bands with IEC 61260 nominal centres from 10 Hz up: 34 of them
/// at 44.1/48 kHz, 37 at 96 kHz.  The frame always carries `RTA_MAX_BANDS`
/// slots and says how many are valid at the current rate.
let RTA_MAX_BANDS: Int = 37
let RTA_BASS_BANDS: Int = 14
/// Largest bin frame the device will ever publish: the 16-byte header, the
/// 512 bins of a 1024-point transform and the repeated sequence byte.  The
/// caps carry the real figure; this is the ceiling used to size a single read.
let RTA_BIN_FRAME_MAX: Int = 16 + 512 + 1

/// Transform sizes on the wire, as FFT orders: 256 to 1024 points.  1024 is the
/// ceiling because the capture buffer is sized for the largest order whatever
/// the applied config.  The caps report the device's own range; these bound the
/// app's own pickers.
let RTA_ORDER_MIN: Int = 8
let RTA_ORDER_MAX: Int = 10

/// How often the engine re-reads each product, in seconds of elapsed time
/// rather than in ticks of the shared poll timer, so the cadence follows the
/// device's frame rate instead of the timer's period.  A bin frame is eight
/// times the traffic of a band read and only turns over once per frame, so it
/// is never read faster than this; the status drives the greyed-out bands and
/// the rotation readout, neither of which needs the frame cadence.
let RTA_MIN_BIN_INTERVAL: TimeInterval = 0.05
let RTA_STATUS_INTERVAL: TimeInterval = 0.5

/// Which side of the chain the engine is tapping.  One engine, so the two taps
/// are exclusive: switching tap restarts the frame and clears the averaging.
let RTA_TAP_INPUT: UInt8  = 0
let RTA_TAP_OUTPUT: UInt8 = 1

/// With MANUAL set, the run state belongs to REQ_RTA_CONTROL entirely: no
/// auto-start on a read and no auto-off.  The Console leaves it clear, so
/// reading band frames is all it takes to keep the analyser alive.
let RTA_FLAG_MANUAL: UInt8 = 0x01

let RTA_STATE_IDLE: UInt8         = 0
let RTA_STATE_CAPTURING: UInt8    = 1
let RTA_STATE_TRANSFORMING: UInt8 = 2

/// Pushed once per applied REQ_RTA_SET_CONFIG, attributed to the writer, so a
/// console sharing the analyser learns another took it without reading back.
/// 17 bytes: v2 header, the applied 12-byte RtaConfig at 4-15, source at 16
/// (notification_protocol_v2_spec.md §3.9).
let NOTIFY_EVT_RTA_CONFIG: UInt8 = 0x0D
let NOTIFY_RTA_CONFIG_SIZE: Int = 17

/// Pushed once per stored source name.  40 bytes: v2 header, source ID at 4,
/// ParamSource at 5, the 32-byte stored name at 8 (all zeros when cleared).
let NOTIFY_EVT_INPUT_SOURCE_NAME: UInt8 = 0x0F
let NOTIFY_INPUT_SOURCE_NAME_SIZE: Int = 40
// Board name stored; same 40-byte layout as NOTIFY_EVT_INPUT_SOURCE_NAME.
let NOTIFY_EVT_DEVICE_NAME: UInt8 = 0x10
/// Pin map generation changed (pin_availability_query_spec.md 9.2); payload u32 at bytes 4-7.
let NOTIFY_EVT_PIN_MAP_CHANGED: UInt8 = 0x11
/// INPUT.SOURCES masks changed; bytes 4 to 7 are the GET reply.  Never sent at boot.
let NOTIFY_EVT_INPUT_SOURCES: UInt8 = 0x16
/// An automation started, tripped or was refused; 8 bytes with the automation at 4,
/// the CS_AUTO_REASON_* at 5 and the event term at 6 (automations_spec.md section 3).
let NOTIFY_EVT_CS_AUTOMATION: UInt8 = 0x17
/// The save state changed; 8 bytes, decoded by `DeviceSaveState`.
let NOTIFY_EVT_SAVE_STATE: UInt8 = 0x18

/// Levels ride the wire as one byte in 0.5 dB steps, with 243 meaning 0 dBFS -
/// six decibels of headroom above it, because upmix-derived rows and hot EQ can
/// legitimately exceed full scale.  0 is the floor (-121.5 dBFS or below).  The
/// caps report the zero point so it is never hard-coded at the point of use;
/// this is the fallback before the first caps read.
let RTA_LEVEL_ZERO_DBFS: UInt8 = 243
let RTA_LEVEL_STEP_DB: Double = 0.5

/// A channel index that means "none" in RtaStatus.
let RTA_CH_NONE: UInt8 = 0xFF

/// Band-centre chunk size: GET_CAPS wValue 1.. returns up to 32 uint16 values.
let RTA_CENTRES_PER_CHUNK: Int = 32

// Subharmonic Synthesizer ("subharm", V29; extended V30): dbx 120A style octave
// divider.  Three fixed program bands (48-72, 72-112 and 112-160 Hz) each drive
// their own divider, producing a real fundamental one octave down (24-36, 36-56
// and 56-80 Hz) at its own level, followed by a gentle 70 Hz LF boost bell.  The
// opposite of psybass: psybass implies a fundamental a small speaker cannot
// play, subharm adds one a big system can.  Same shape as psybass on the wire -
// one global parameter set applied to the outputs a 16-bit mask selects.
// The block occupies 0x10-0x1F, 0x2C-0x2F and 0xA9-0xAE; 0x10-0x1F are the first
// application commands allocated inside 0x00-0x1F.
/// Read-only: the worst-case gain of the current configuration, in dB.  The
/// effect is amplitude-linear, so cutting the preamp feeding the masked outputs
/// by this much is an exact fix rather than an approximation.  Computed from
/// live state on every GET, so a SET may be followed immediately by this GET.
// V30 additions.  The third band and the selectivity/ceiling settings all feed
// the coefficient recompute, so each of their SETs is followed by a headroom
// re-read exactly like the first three levels.
/// Read-only: a decaying peak of the synthesized sub per output channel, one
/// uint16 LE each on the same 0..32767 scale as SystemStatusPacket.peaks.  It
/// meters the sub alone rather than the output, which is what makes it useful
/// while the band levels are being dialled in.
/// Runtime-only monitoring aid: masked outputs carry the synthesized sub with
/// the program signal removed.  Never persisted and absent from the bulk wire
/// format, so no saved configuration can leave a device playing without program.
/// Factory-default subharm output mask (all outputs).  Safe because the effect
/// ships disabled; a real setup masks exactly the subwoofer or full-range
/// outputs, since a satellite's highpass crossover removes the sub again.
let SUBHARM_DEFAULT_OUTPUT_MASK: UInt16 = 0xFFFF
/// Band level range (dB).  The floor turns a band off and skips its divider.
/// The top is deliberately well above unity so the synthesized octave can sit
/// louder than the bass that produced it, and so a hot level into the ceiling
/// works as a sub maximizer.  Firmware older than caps v16 clamps to +6; there
/// is no wire-format change to gate on, and a refresh corrects the field.
let SUBHARM_LEVEL_MIN: Float = -30.0
let SUBHARM_LEVEL_MAX: Float = 12.0
/// LF boost bell range (dB); 0 skips the stage.  The ceiling keeps the RP2040
/// Q28 sum inside its representable range at every legal setting.
let SUBHARM_BOOST_MIN: Float = 0.0
let SUBHARM_BOOST_MAX: Float = 6.0
/// Selectivity mode: which kind of bass material gets a sub.  `percussive`
/// favours short bursts after an attack, `sustained` notes that have already
/// been ringing.  Depth and hold are ignored while the mode is `all`.
let SUBHARM_SELECT_ALL: Int        = 0
let SUBHARM_SELECT_PERCUSSIVE: Int = 1
let SUBHARM_SELECT_SUSTAINED: Int  = 2
/// How hard the unfavoured material is gated down (%); 0 makes the selectivity
/// inaudible whatever the mode, 100 is full gating.
let SUBHARM_DEPTH_MIN: Float = 0.0
let SUBHARM_DEPTH_MAX: Float = 100.0
/// The span the selectivity decision is made over (ms): the burst length after
/// an attack in percussive mode, the ring time before the sub opens in sustained.
let SUBHARM_HOLD_MIN_MS: Float = 50.0
let SUBHARM_HOLD_MAX_MS: Float = 400.0
/// Soft limit on the synthesized sub before it is mixed in (dBFS).  It is an
/// absolute level, so a ceiling at full scale limits nothing and means "off".
let SUBHARM_CEILING_MIN: Float = -40.0
let SUBHARM_CEILING_MAX: Float = 0.0
/// Full-scale value of one REQ_GET_SUBHARM_METER entry, matching the peaks
/// scale in SystemStatusPacket so one meter widget can be driven from either.
let SUBHARM_METER_FULL_SCALE: Float = 32767.0
/// Fixed band edges (Hz).  Band 0 listens to 48-72 Hz and synthesizes 24-36 Hz,
/// band 1 to 72-112 Hz for 36-56 Hz, band 2 to 112-160 Hz for 56-80 Hz.  The LF
/// boost bell sits at 70 Hz with Q 0.9, filling the gap between sub and program
/// mid-bass.  160 Hz is also the anti-alias corner for the decimated core.
let SUBHARM_BAND_LO_HZ: Float   = 48.0
let SUBHARM_BAND_MID_HZ: Float  = 72.0
let SUBHARM_BAND_HI_HZ: Float   = 112.0
let SUBHARM_BAND_TOP_HZ: Float  = 160.0
let SUBHARM_BOOST_HZ: Float     = 70.0
let SUBHARM_BOOST_Q: Float      = 0.9
/// The divider's natural gain: a band sine flipped once per cycle puts 0.849 of
/// the band amplitude at f/2 (the rest lands on 3f/2 upward and is lowpassed
/// away).  A band at 0 dB is therefore 1.4 dB below the program it came from.
let SUBHARM_DIVIDER_GAIN: Float = 0.849

// Tube Modeller ("tube", V31): valve-style harmonic colour, sag compression and an
// optional output stage, per output channel through a 16-bit mask like psybass.
// Unlike every other module it has one indexed SET/GET pair: wValue carries the
// parameter index and every payload is a float32, including the bools, the mask
// and the enums.  See tube_preamp_spec.md.

/// Parameter indices (wValue low byte), in wire order.  An out-of-range index
/// makes a SET a no-op and a GET STALL.
let TUBE_PARAM_ENABLED: UInt16      = 0
let TUBE_PARAM_OUTPUT_MASK: UInt16  = 1
let TUBE_PARAM_TUBE_TYPE: UInt16    = 2
let TUBE_PARAM_DRIVE_DB: UInt16     = 3
let TUBE_PARAM_BIAS_PCT: UInt16     = 4
let TUBE_PARAM_ASYM_DB: UInt16      = 5
let TUBE_PARAM_HARDNESS_PCT: UInt16 = 6
let TUBE_PARAM_SAG_PCT: UInt16      = 7
let TUBE_PARAM_RECTIFIER: UInt16    = 8
let TUBE_PARAM_XFMR_ENABLED: UInt16 = 9
let TUBE_PARAM_XFMR_DAMPING: UInt16 = 10
let TUBE_PARAM_XFMR_RES_HZ: UInt16  = 11
let TUBE_PARAM_MIX_PCT: UInt16      = 12
let TUBE_PARAM_TRIM_DB: UInt16      = 13
let TUBE_NUM_PARAMS: UInt16         = 14

/// Parameter ranges (spec §2).  The firmware clamps silently; the app clamps the
/// same way so its state matches without a read-back.
/// The -30 dB floor puts the knee 30 dB above full scale, close to
/// transparent, and is also a fixed-point constraint: the makeup scales reach
/// 105 there with maximum asymmetry, the most the RP2040 Q28 budget allows.
let TUBE_DRIVE_MIN: Float    = -30.0
let TUBE_DRIVE_MAX: Float    = 24.0
let TUBE_BIAS_MIN: Float     = -100.0
let TUBE_BIAS_MAX: Float     = 100.0
let TUBE_ASYM_MIN: Float     = -12.0
let TUBE_ASYM_MAX: Float     = 12.0
let TUBE_HARDNESS_MIN: Float = 0.0
let TUBE_HARDNESS_MAX: Float = 100.0
let TUBE_SAG_MIN: Float      = 0.0
let TUBE_SAG_MAX: Float      = 100.0
/// Damping factor of the modelled amplifier: the speaker's nominal impedance
/// over the amplifier's source impedance.  It sets both the bell at resonance
/// and the lift at the top, so 1 is the loosest valve amp and 20 is near flat.
let TUBE_XFMR_DAMPING_MIN: Float = 1.0
let TUBE_XFMR_DAMPING_MAX: Float = 20.0
/// Where the loudspeaker resonates in its enclosure, which is where the bell
/// sits.  Q is fixed at 0.707, so the bump is broad.
let TUBE_XFMR_RES_MIN: Float = 30.0
let TUBE_XFMR_RES_MAX: Float = 150.0
let TUBE_MIX_MIN: Float      = 0.0
let TUBE_MIX_MAX: Float      = 100.0
let TUBE_TRIM_MIN: Float     = -12.0
let TUBE_TRIM_MAX: Float     = 12.0

/// Factory defaults (spec §2; the character knobs are the 12AX7 row).  They are
/// chosen to be subtle rather than an obvious effect: at -12 dB drive the knee
/// sits 12 dB above full scale, so enabling the module is level-neutral and adds
/// about 0.23 % second-harmonic-led distortion at -12 dBFS.
let TUBE_DEFAULT_TUBE_TYPE: Int      = 1
let TUBE_DEFAULT_RECTIFIER: Int      = 1
let TUBE_DEFAULT_OUTPUT_MASK: UInt16 = 0xFFFF
let TUBE_DEFAULT_DRIVE_DB: Float     = -12.0
let TUBE_DEFAULT_BIAS_PCT: Float     = 10.0
let TUBE_DEFAULT_ASYM_DB: Float      = 3.0
let TUBE_DEFAULT_HARDNESS_PCT: Float = 40.0
let TUBE_DEFAULT_SAG_PCT: Float      = 15.0
let TUBE_DEFAULT_XFMR_ENABLED: Bool = true
let TUBE_DEFAULT_XFMR_DAMPING: Float = 2.0
let TUBE_DEFAULT_XFMR_RES_HZ: Float  = 95.0
let TUBE_DEFAULT_MIX_PCT: Float      = 100.0
let TUBE_DEFAULT_TRIM_DB: Float      = 0.0

let TUBE_TYPE_CUSTOM: Int = 0
let TUBE_TYPE_MAX: Int    = 16
let TUBE_RECT_SOLID_STATE: Int = 0
let TUBE_RECT_MAX: Int         = 3

/// One tube-type row (spec §2.3).  Selecting a type makes the firmware copy
/// these four values into the character knobs; the app mirrors the copy so the
/// knobs move at once rather than waiting for a read-back.
struct TubeTypeRow {
    let name: String
    let style: String
    let biasPct: Float
    let asymDB: Float
    let hardnessPct: Float
    let sagPct: Float
    /// Push-pull power stages cancel even harmonics by construction, so their
    /// character comes from hardness, sag and the output stage; the UI suggests
    /// enabling it.
    var pushPull: Bool = false

    /// The first of the equivalent names, short enough for a chip.
    var shortName: String { name.components(separatedBy: " / ").first ?? name }
}

/// Indexed by `tube_type`; index 0 is Custom and carries no row.  Rows never
/// renumber in the firmware, so the index is safe to persist.  The values are
/// scaled for a clean default: asymmetry and hardness carry each tube's
/// identity and only act at the knee, so drive brings the character out, while
/// bias and sag stay low so the default stays transparent.
let TUBE_TYPE_ROWS: [TubeTypeRow?] = [
    nil,
    TubeTypeRow(name: "12AX7 / ECC83",       style: "High-gain preamp triode",              biasPct: 10, asymDB: 3, hardnessPct: 40, sagPct: 15),
    TubeTypeRow(name: "5751",                style: "Cooler 12AX7",                         biasPct: 8,  asymDB: 3, hardnessPct: 35, sagPct: 12),
    TubeTypeRow(name: "12AT7 / ECC81",       style: "Medium-gain driver, more odd-order",   biasPct: 5,  asymDB: 2, hardnessPct: 55, sagPct: 10),
    TubeTypeRow(name: "12AY7",               style: "Tweed front end, gentle",              biasPct: 7,  asymDB: 4, hardnessPct: 25, sagPct: 15),
    TubeTypeRow(name: "12AU7 / ECC82",       style: "Clean line stage",                     biasPct: 5,  asymDB: 5, hardnessPct: 20, sagPct: 8),
    TubeTypeRow(name: "6SN7",                style: "Octal hi-fi line stage, sweet",        biasPct: 7,  asymDB: 6, hardnessPct: 15, sagPct: 10),
    TubeTypeRow(name: "6SL7",                style: "Octal high-mu, rounder knee",          biasPct: 10, asymDB: 3, hardnessPct: 30, sagPct: 15),
    TubeTypeRow(name: "6DJ8 / ECC88 / 6922", style: "Clean, hard when pushed",              biasPct: 3,  asymDB: 2, hardnessPct: 60, sagPct: 5),
    TubeTypeRow(name: "EF86 / 6267",         style: "Pentode preamp, symmetric bite",       biasPct: 2,  asymDB: 0, hardnessPct: 75, sagPct: 12),
    TubeTypeRow(name: "6SJ7",                style: "Octal pentode, softer than EF86",      biasPct: 3,  asymDB: 1, hardnessPct: 65, sagPct: 15),
    TubeTypeRow(name: "EL84 / 6BQ5",         style: "Push-pull power, chimey",              biasPct: 0,  asymDB: 0, hardnessPct: 50, sagPct: 25, pushPull: true),
    TubeTypeRow(name: "EL34",                style: "Push-pull power, mid crunch, deep sag", biasPct: 0, asymDB: 0, hardnessPct: 60, sagPct: 30, pushPull: true),
    TubeTypeRow(name: "6L6 / 5881",          style: "Push-pull power, tight",               biasPct: 0,  asymDB: 0, hardnessPct: 55, sagPct: 18, pushPull: true),
    TubeTypeRow(name: "6V6",                 style: "Push-pull power, early breakup, heavy sag", biasPct: 0,  asymDB: 0, hardnessPct: 35, sagPct: 30, pushPull: true),
    TubeTypeRow(name: "KT88 / 6550",         style: "Push-pull hi-fi power, near linear",   biasPct: 0,  asymDB: 0, hardnessPct: 45, sagPct: 10, pushPull: true),
    TubeTypeRow(name: "300B / 2A3",          style: "Single-ended DHT, pure even harmonics", biasPct: 12, asymDB: 6, hardnessPct: 10, sagPct: 12),
]

/// Display name for a tube_type value, including Custom.
func tubeTypeName(_ type: Int) -> String {
    if type == TUBE_TYPE_CUSTOM { return "Custom" }
    if type > 0, type < TUBE_TYPE_ROWS.count, let row = TUBE_TYPE_ROWS[type] { return row.name }
    return "Type \(type)"
}

/// Rectifier styles (spec §2.9).  The depth scale multiplies sag; solid state
/// switches sag off entirely.
struct TubeRectifierRow {
    let name: String
    let depthScale: Float
    let attackMs: Float
    let releaseMs: Float
}

let TUBE_RECTIFIER_ROWS: [TubeRectifierRow] = [
    TubeRectifierRow(name: "Solid state", depthScale: 0.0, attackMs: 0,  releaseMs: 0),
    TubeRectifierRow(name: "GZ34 / 5AR4", depthScale: 0.6, attackMs: 5,  releaseMs: 120),
    TubeRectifierRow(name: "5U4",         depthScale: 1.0, attackMs: 8,  releaseMs: 200),
    TubeRectifierRow(name: "5Y3",         depthScale: 1.3, attackMs: 10, releaseMs: 300),
]

func tubeRectifierName(_ rect: Int) -> String {
    rect >= 0 && rect < TUBE_RECTIFIER_ROWS.count ? TUBE_RECTIFIER_ROWS[rect].name : "Rectifier \(rect)"
}

// Output Limiter (V32): a brickwall lookahead peak limiter on every output, each
// with its own enable, threshold, release and link group.  One opcode carries
// everything: OUT sets, IN gets, wValue = (output << 8) | index, payload float32
// for every parameter.  See output_limiter_spec.md.

/// Parameter indices (wValue low byte).  A bad index or output STALLs a GET and
/// is a silent no-op on a SET.
let LIMITER_PARAM_ENABLED: UInt8      = 0
let LIMITER_PARAM_THRESHOLD_DB: UInt8 = 1
let LIMITER_PARAM_RELEASE_MS: UInt8   = 2
let LIMITER_PARAM_LINK_GROUP: UInt8   = 3
let LIMITER_NUM_PARAMS: UInt8         = 4
/// Output byte that makes a SET apply to every output.
let LIMITER_ALL_OUTPUTS: UInt8 = 0xFF

let LIMITER_THRESHOLD_MIN: Float = -30.0
let LIMITER_THRESHOLD_MAX: Float = 0.0
let LIMITER_RELEASE_MIN: Float   = 10.0
let LIMITER_RELEASE_MAX: Float   = 1000.0
/// 0 = unlinked; outputs sharing a group 1..4 apply the deepest reduction any
/// participating member needs.
let LIMITER_LINK_GROUP_MAX: Int  = 4
/// -1 dBFS leaves room for inter-sample overshoot in a DAC (spec §7).
let LIMITER_DEFAULT_THRESHOLD_DB: Float = -1.0
let LIMITER_DEFAULT_RELEASE_MS: Float   = 100.0
/// Fixed by the algorithm: the audio is delayed two 16-sample decision blocks
/// on every output while any limiter is on, and not at all otherwise.
let LIMITER_LOOKAHEAD_SAMPLES: Int = 32
let LIMITER_BLOCK_SAMPLES: Int     = 16

/// Display name for a link_group value.
func limiterLinkGroupName(_ group: Int) -> String {
    group == 0 ? "Unlinked" : "Group \(group)"
}

// Output latency: how full the output rings are kept, picked from
// a fixed option table the device reports.  OUTPUT.LATENCY sets a 1-byte option
// ID; OUTPUT.LATENCY_STATUS reads the 12-byte status and OUTPUT.LATENCY_OPTIONS
// the table as 8-byte entries.  Stored device-globally, never in a preset.
// See current_architecture.md "Output Latency".
let OUTPUT_LATENCY_STATUS_SIZE: Int = 12
let OUTPUT_LATENCY_OPTION_SIZE: Int = 8
/// The ID a factory-fresh device runs (4 ms).  IDs are stable; 0 is never valid.
let OUTPUT_LATENCY_DEFAULT_ID: UInt8 = 5
/// The option needs a sample-stream input (S/PDIF, I2S, ADAT); on USB it runs
/// as the lowest standard option instead.
let OUTPUT_LATENCY_FLAG_STREAM_ONLY: UInt8 = 0x01
/// Refused while any output slot is PWM (the 0.67, 1 and 2 ms options); a
/// stored request runs as 3 ms meanwhile and is never rewritten.
let OUTPUT_LATENCY_FLAG_NOT_PWM: UInt8 = 0x02
/// Set in a table entry when the option runs as itself on the active source.
let OUTPUT_LATENCY_WIRE_AVAILABLE: UInt8 = 0x80

// Stereo Upmixer (V25): derives Centre + Left/Right Surround as ordinary matrix
// source rows (2 = C, 3 = Ls, 4 = Rs) from a plain stereo input.  RP2350 only;
// on RP2040 the SETs STALL and the GETs return all-zero payloads.  See
// Documentation/Features/upmixer_spec.md.  Live single-parameter SETs carry the
// param id in wValue and a 4-byte LE float payload (including enable/modes, which
// the firmware rounds).  SET_CONFIG applies a whole 44-byte packet atomically.

// Upmix parameter ids (wValue of REQ_UPMIX_SET/GET_PARAM; spec §4 table).
let UPMIX_PARAM_ENABLED:       UInt16 = 0
let UPMIX_PARAM_CENTER_MODE:   UInt16 = 1
let UPMIX_PARAM_SURROUND_MODE: UInt16 = 2
let UPMIX_PARAM_STRENGTH:      UInt16 = 3
let UPMIX_PARAM_CENTER_WIDTH:  UInt16 = 4
let UPMIX_PARAM_THRESHOLD:     UInt16 = 5
let UPMIX_PARAM_ATTACK:        UInt16 = 6
let UPMIX_PARAM_RELEASE:       UInt16 = 7
let UPMIX_PARAM_DET_HPF:       UInt16 = 8
let UPMIX_PARAM_SUR_DELAY:     UInt16 = 9
let UPMIX_PARAM_SUR_HPF:       UInt16 = 10
let UPMIX_PARAM_SUR_LPF:       UInt16 = 11
let UPMIX_PARAM_DECORR:        UInt16 = 12
// Presence (V26+): centre presence bell gain at a fixed 3 kHz / Q 0.6.  Via
// SET/GET_PARAM the value is a plain float dB (-12..+12); in the config packet
// and presets it is packed into config byte 3 as `presence_q1` (i8 = dB x 2).
let UPMIX_PARAM_PRESENCE:      UInt16 = 13

// Centre engine modes (UPMIX_PARAM_CENTER_MODE).  OFF was appended as 2 rather
// than renumbered to match the surround enum's OFF-first layout, because moving
// 0/1 would have silently remapped existing hosts and saved presets.
let UPMIX_CENTER_MODE_PASSIVE:  Int = 0
let UPMIX_CENTER_MODE_ADAPTIVE: Int = 1
let UPMIX_CENTER_MODE_OFF:      Int = 2   // V27+: no C output, L/R bit-exact
// Surround engine modes (UPMIX_PARAM_SURROUND_MODE).
let UPMIX_SURROUND_MODE_OFF:      Int = 0
let UPMIX_SURROUND_MODE_PASSIVE:  Int = 1
let UPMIX_SURROUND_MODE_ADAPTIVE: Int = 2

// UpmixStatus.parked_reason (spec §6.3).
let UPMIX_PARKED_ACTIVE:        UInt8 = 0
let UPMIX_PARKED_DISABLED:      UInt8 = 1
/// v2: no enabled profile serves the active input count (v1: input not stereo).
let UPMIX_PARKED_NO_PROFILE:    UInt8 = 2
let UPMIX_PARKED_RATE_TOO_HIGH: UInt8 = 3
let UPMIX_PARKED_NO_SOURCE:     UInt8 = 4   // a source channel is not present
let UPMIX_PARKED_FADING:        UInt8 = 5
let UPMIX_PARKED_NOTHING_ROUTED: UInt8 = 6

/// Byte length of UpmixConfigPacket bytes 0..43 (FX.UPMIX_CONFIG).
let UPMIX_CONFIG_PACKET_SIZE: Int    = 44
/// Byte length of UpmixConfigPacket bytes 44..79 (FX.UPMIX_CONFIG_EXT).
let UPMIX_CONFIG_EXT_SIZE: Int       = 36
/// Byte length of the UpmixStatus telemetry response (v2 spec §7.4).
let UPMIX_STATUS_SIZE: UInt16        = 32

// Upmixer v2 (wire V35): two profiles, selectable source pair, module routing.
// Per-parameter commands take wValue = profile; FX.UPMIX_ROUTE takes
// (profile << 8) | generated channel.
let UPMIX_PARAM_SRC_A:         UInt16 = 14
let UPMIX_PARAM_SRC_B:         UInt16 = 15
let UPMIX_PARAM_ACTIVE_COUNTS: UInt16 = 16
let UPMIX_PARAM_BACK_OFFSET:   UInt16 = 17
let UPMIX_NUM_PROFILES: Int          = 2
/// Generated channels: A', B', C, SA, SB, BA, BB.
let UPMIX_NUM_GEN: Int               = 7
/// Role-neutral names (the source can be any pair) and their short forms.
let UPMIX_GEN_NAMES = ["Front A", "Front B", "Centre", "Side A", "Side B", "Back A", "Back B"]
let UPMIX_GEN_SHORT = ["A′", "B′", "C", "SA", "SB", "BA", "BB"]
let UPMIX_GEN_A: Int  = 0, UPMIX_GEN_B: Int = 1, UPMIX_GEN_C: Int = 2
let UPMIX_GEN_SA: Int = 3, UPMIX_GEN_SB: Int = 4, UPMIX_GEN_BA: Int = 5, UPMIX_GEN_BB: Int = 6
/// Route trim in 0.5 dB steps: -40..+6 dB.
let UPMIX_TRIM_MIN_Q1: Int           = -80
let UPMIX_TRIM_MAX_Q1: Int           = 12
let UPMIX_ROUTE_INVERT: UInt8        = 0x01
/// active_counts bit k = 2(k+1) active input channels.
let UPMIX_COUNTS_MASK: UInt8         = 0x0F
let UPMIX_DEFAULT_ACTIVE_COUNTS: UInt8 = 0x01
let UPMIX_BACK_OFFSET_MIN: Float     = 0
let UPMIX_BACK_OFFSET_MAX: Float     = 10
let UPMIX_DEFAULT_BACK_OFFSET: Float = 2

// Stereo Spatializer (wire V36, FX 0xB0-0xBA, both platforms).  One global
// configuration applied to the output pairs in the pair mask.
let SPATIAL_MODE_WIDTH: Int          = 0
let SPATIAL_MODE_XTC: Int            = 1
let SPATIAL_CONFIG_SIZE: Int         = 32
let SPATIAL_WIDTH_RANGE: ClosedRange<Float>  = 0...200
let SPATIAL_SHELF_RANGE: ClosedRange<Float>  = 100...1500
let SPATIAL_SPAN_RANGE: ClosedRange<Float>   = 5...30
let SPATIAL_ATTEN_RANGE: ClosedRange<Float>  = 2.5...20
let SPATIAL_MID_RANGE: ClosedRange<Float>    = 0...100
let SPATIAL_TRIM_RANGE: ClosedRange<Float>   = -12...0
let SPATIAL_DEFAULT_PAIRS: UInt8     = 0x01
let SPATIAL_DEFAULT_WIDTH: Float     = 125
let SPATIAL_DEFAULT_BASS_WIDTH: Float = 150
let SPATIAL_DEFAULT_SHELF: Float     = 700
let SPATIAL_DEFAULT_SPAN: Float      = 10
let SPATIAL_DEFAULT_ATTEN: Float     = 3
let SPATIAL_DEFAULT_MID: Float       = 100
let SPATIAL_DEFAULT_TRIM: Float      = 0

// Matrix mixer request codes

// Core 1 mode request codes

// Pin configuration request codes

// Device identification request codes

// Output slot types (OUTPUT.TYPE, WireI2SConfig.output_types).
let OUTPUT_TYPE_SPDIF: UInt8 = 0
let OUTPUT_TYPE_I2S: UInt8   = 1
/// Two pins per slot, the A and B outputs of one hardware PWM slice.
let OUTPUT_TYPE_PWM: UInt8   = 2

/// Factory data pins of the output slots (a PWM slot's left pin), and the PWM
/// right pins, each the slice partner (pin XOR 1) of its data pin.  The two
/// collide: each slot's default right pin is a neighbour's data pin.
let OUTPUT_PIN_DEFAULTS: [UInt8]   = [6, 7, 8, 9]
let OUTPUT_PIN_R_DEFAULTS: [UInt8] = [7, 6, 9, 8]

/// PWM quality level per slot (OUTPUT.PWM_LEVEL); stored for every slot type.
let PWM_LEVEL_LOW: UInt8     = 0
let PWM_LEVEL_MEDIUM: UInt8  = 1
let PWM_LEVEL_HIGH: UInt8    = 2
let PWM_LEVEL_DEFAULT: UInt8 = PWM_LEVEL_HIGH

/// Any pin SET given this resets the pin to its default (a PWM right pin: the left pin's partner).
let PIN_RESET_TO_DEFAULT: UInt8 = 0xFF

/// Hardware PWM slice of a GPIO (RP2350 GPIO 32+ wrap onto slices 8..11).
func pwmSlice(of gpio: UInt8) -> Int {
    gpio < 32 ? Int((gpio >> 1) & 7) : 8 + Int((gpio >> 1) & 3)
}

/// Whether two pins are the A and B outputs of one slice, the only valid PWM pair.
/// The device also excludes the soft VCXO slice; PWM_PIN_AVAIL leaves those pins out.
func pwmPinsPair(_ a: UInt8, _ b: UInt8) -> Bool {
    a != b && pwmSlice(of: a) == pwmSlice(of: b) && (a & 1) != (b & 1)
}

/// Role byte carried in the REQ_SET/GET_I2S_BCK_PIN wValue high byte
/// (clock_pins_spec.md §3).  Legacy hosts send a bare GPIO (role 0 implicit).
let I2S_BCK_ROLE_MASTER: UInt8    = 0      // master/unified clock pair
let I2S_BCK_ROLE_SLAVE: UInt8     = 1      // slave clock pair (SPLIT mode only)

// ADAT bulk output request codes (RP2350 only).  Streams all 8 main output
// channels (post-EQ/crossover/gain/mute/delay) as one ADAT lightpipe signal on
// a single GPIO, concurrent with the SPDIF/I2S/PWM slots.  See
// Documentation/Features/adat_output_spec.md.  SETs are IN-direction transfers
// carrying the value in wValue and returning a PIN_CONFIG_* status byte (same
// shape as REQ_SET_SPDIF_RX_PIN).  On RP2040 both SETs return INVALID_OUTPUT
// and the GETs return zeros.

/// Platform default ADAT data GPIO (PICO_ADAT_PIN); pin 0 in flash/wire means
/// "unset, use this default".
let ADAT_PIN_DEFAULT: UInt8       = 12

// ADAT input request codes (RP2350 only).  A selectable 8-channel input source
// (INPUT_SOURCE_ADAT = 3): one TOSLINK receiver feeds 8 channels of 24-bit audio
// into input channels 0..7 of the unified channel model.  See
// Documentation/Features/adat_input_spec.md.  SETs carry the value in wValue and
// return a PIN_CONFIG_* status byte; on RP2040 0x68/0x6A return INVALID_OUTPUT
// and 0x6E returns 20 zero bytes (the config GETs still round-trip).  There is no
// free default GPIO: the pin ships unset (0xFF) and must be assigned before
// enable.  Order matters - set the pin (0x6A) before enabling (0x68).

/// ADAT input RX GPIO sentinel meaning "unset" (no default pin is free).
let ADAT_INPUT_PIN_UNSET: UInt8   = 0xFF

// ADAT input clock mode (REQ_SET/GET_ADAT_INPUT_CLOCK_MODE).  MASTER (default):
// DSPi owns the sample rate via REQ_SET_INPUT_RATE and the returning ADAT stream
// is already in DSPi's clock domain (no servo).  SLAVE: external gear owns the
// clock, the wire rate is auto-detected, and every output is servo rate-matched.
let ADAT_INPUT_CLOCK_MODE_MASTER: UInt8 = 0
let ADAT_INPUT_CLOCK_MODE_SLAVE: UInt8  = 1

// Clip detection request codes

// Pin configuration status codes
let PIN_CONFIG_SUCCESS: UInt8        = 0x00
let PIN_CONFIG_INVALID_PIN: UInt8    = 0x01
let PIN_CONFIG_PIN_IN_USE: UInt8     = 0x02
let PIN_CONFIG_INVALID_OUTPUT: UInt8 = 0x03
let PIN_CONFIG_OUTPUT_ACTIVE: UInt8  = 0x04
// A non-pin field is out of range (UART baud, I2C address).  Shared with the
// control-interface SET commands (0xF5 / 0xF7); see control_interfaces_spec.md §2.3.
let PIN_CONFIG_INVALID_PARAM: UInt8  = 0x05
// Console only, never on the wire: refused over this link (VC_ERR_BLOCKED, a
// wired-only SET over Wi-Fi).  Distinct from 0xFF, which means no answer.
let PIN_CONFIG_WIRED_ONLY: UInt8     = 0xFE

// Bulk parameters (STORE.ALL_PARAMS): one flat WireBulkParams image, sized for
// RP2350 on both platforms; RP2040 zero-pads the entries it lacks.  Only this
// exact version is accepted.  Layout: firmware bulk_params.h.
/// V41 groups the image by owner: the sound sections a preset holds, then what
/// the active preset recalls, then the device's own settings.  V42 adds the output block byte.
let WIRE_FORMAT_VERSION: Int            = 42
let BULK_PARAMS_SIZE: UInt16            = 5692

/// Wire array dimensions (RP2350 counts; the header carries the live ones).
let WIRE_MAX_OUTPUT_CHANNELS: Int       = 8
let WIRE_MAX_CHANNELS: Int              = 16
let WIRE_MAX_PIN_OUTPUTS: Int           = 4

// --- V41 absolute section offsets: the sound ---
let BULK_BYPASS_OFFSET: Int             = 16
/// enabled, treble_enabled, output_mask u16, then ref_spl and intensity as f32.
let BULK_LOUDNESS_OFFSET: Int           = 20
let BULK_CROSSFEED_OFFSET: Int          = 32
let BULK_CROSSPOINT_OFFSET: Int         = 48    // crosspoints[8][8]
let BULK_OUTPUTS_OFFSET: Int            = 560   // WireOutputChannel[8]
let BULK_DELAYS_OFFSET: Int             = 656   // float delay_ms[16]
let BULK_PREAMP_OFFSET: Int             = 720   // preamp_db[8]
let BULK_EQ_OFFSET: Int                 = 752   // eq[16][12]
/// crossovers[8][4], one row per output: inputs have no crossover.
let BULK_CROSSOVER_OFFSET: Int          = 3824
let BULK_CHANNEL_NAMES_OFFSET: Int      = 4336  // names[16][32]
let BULK_LEVELLER_OFFSET: Int           = 4848  // 20 bytes, detector/apply masks at +16/+17
/// WirePsybassParams: enabled+reserved, output_mask u16 (+2), then five floats
/// cutoff/harmonics/drive/character/original (+4/+8/+12/+16/+20).
let BULK_PSYBASS_OFFSET: Int            = 4868
/// WireSubharmParams (36 bytes): enabled (+0), reserved (+1), output_mask u16
/// (+2), floats low/high/boost (+4/+8/+12), top_db (+16), select_depth (+20),
/// select_hold_ms (+24), ceiling_db (+28), select_mode (+32), link_pairs (+33).
/// `solo` is absent by design, so a bulk apply never changes it.
let BULK_SUBHARM_OFFSET: Int            = 4892
let WIRE_SUBHARM_PARAMS_SIZE: Int       = 36
/// WireTubeParams (48 bytes): enabled (+0), tube_type (+1), rectifier (+2),
/// xfmr_enabled (+3), output_mask u16 (+4), then nine floats from +8 and a
/// reserved float (+44).
let BULK_TUBE_OFFSET: Int               = 4928
let WIRE_TUBE_PARAMS_SIZE: Int          = 48
/// WireSpatialParams, byte-identical to SpatialConfigPacket.
let BULK_SPATIAL_OFFSET: Int            = 4976
/// upmix[2], one per profile: the 44-byte UpmixConfigPacket, then its
/// 36-byte extension.
let BULK_UPMIX_OFFSET: Int              = 5008
let WIRE_UPMIX_PROFILE_SIZE: Int        = 80
/// links[12] sits at BULK_LINKS_OFFSET, between the upmixer and the tone controls.
/// WireToneParams (16 bytes): enabled, reserved, output_mask u16, then bass,
/// treble and tilt as f32 dB.
let BULK_TONE_OFFSET: Int               = 5456
let WIRE_TONE_PARAMS_SIZE: Int          = 16
/// What the active preset recalls besides its sound (PresetRecall bits).
let BULK_PRESET_RECALL_OFFSET: Int      = 5472

// --- V41: the device's own settings ---
/// The stored WiringRecord, byte for byte.  A pin of 0 means unset.
let BULK_WIRING_OFFSET: Int                 = 5476
let WIRING_RECORD_SIZE: Int                 = 44
let BULK_OUTPUT_PINS_OFFSET: Int            = BULK_WIRING_OFFSET          // [8]
let BULK_OUTPUT_TYPES_OFFSET: Int           = BULK_WIRING_OFFSET + 8      // [4]
let BULK_I2S_BCK_PIN_OFFSET: Int            = BULK_WIRING_OFFSET + 12
let BULK_MCK_PIN_OFFSET: Int                = BULK_WIRING_OFFSET + 13
let BULK_MCK_ENABLED_OFFSET: Int            = BULK_WIRING_OFFSET + 14
let BULK_MCK_MULTIPLIER_OFFSET: Int         = BULK_WIRING_OFFSET + 15     // 0 = 128x, 1 = 256x
let BULK_SPDIF_RX_PIN_OFFSET: Int           = BULK_WIRING_OFFSET + 16
let BULK_I2S_RX_PIN_OFFSET: Int             = BULK_WIRING_OFFSET + 17     // stereo pair 0
/// The I2S input rate enum plus one, 0 = unset.
let BULK_I2S_INPUT_RATE_P1_OFFSET: Int      = BULK_WIRING_OFFSET + 18
let BULK_I2S_INPUT_CHANNELS_OFFSET: Int     = BULK_WIRING_OFFSET + 19
let BULK_I2S_RX_PIN_EXT_OFFSET: Int         = BULK_WIRING_OFFSET + 20     // [3], pairs 1..3
let BULK_ADAT_ENABLED_OFFSET: Int           = BULK_WIRING_OFFSET + 23
let BULK_ADAT_PIN_OFFSET: Int               = BULK_WIRING_OFFSET + 24
/// The S/PDIF count and the S/PDIF and I2S switches in one byte (InputBlocks).
let BULK_INPUT_BLOCKS_OFFSET: Int           = BULK_WIRING_OFFSET + 25
let BULK_SPDIF_RX_PIN_EXT_OFFSET: Int       = BULK_WIRING_OFFSET + 26     // [2], inputs 2 and 3
let BULK_I2S_CLOCK_MODE_OFFSET: Int         = BULK_WIRING_OFFSET + 28     // 0 master, 1 slave
let BULK_I2S_CLOCK_PIN_MODE_OFFSET: Int     = BULK_WIRING_OFFSET + 29     // 0 unified, 1 split
let BULK_I2S_BCK_PIN_SLAVE_OFFSET: Int      = BULK_WIRING_OFFSET + 30
let BULK_ADAT_INPUT_PIN_OFFSET: Int         = BULK_WIRING_OFFSET + 31     // 0xFF = unset
let BULK_ADAT_INPUT_ENABLED_OFFSET: Int     = BULK_WIRING_OFFSET + 32
let BULK_ADAT_INPUT_CLOCK_MODE_OFFSET: Int  = BULK_WIRING_OFFSET + 33     // 0 master, 1 slave
let BULK_SPDIF_RX_PIN4_OFFSET: Int          = BULK_WIRING_OFFSET + 34
let BULK_OUTPUT_PINS_R_OFFSET: Int          = BULK_WIRING_OFFSET + 35     // [4], PWM right
let BULK_PWM_LEVELS_OFFSET: Int             = BULK_WIRING_OFFSET + 39     // [4]
/// The main output count and switch in one byte (OutputBlock).
let BULK_OUTPUT_BLOCK_OFFSET: Int           = BULK_WIRING_OFFSET + 43
let BULK_INPUT_SOURCE_OFFSET: Int       = 5520
let BULK_MASTER_VOLUME_OFFSET: Int      = 5524
let BULK_USER_VOLUME_OFFSET: Int        = 5540  // user_volume_db, user_mute
let BULK_LG_OFFSET: Int                 = 5556
let BULK_DAC_HW_MUTE_OFFSET: Int        = 5572
/// WireLimiterParams: one WireLimiterOutput per output - enabled (+0),
/// link_group (+1), two reserved bytes, threshold_db (+4), release_ms (+8).
/// Records past the device's output count are zero.
let BULK_LIMITER_OFFSET: Int            = 5588
let WIRE_LIMITER_OUTPUT_SIZE: Int       = 12
let WIRE_LIMITER_PARAMS_SIZE: Int       = WIRE_LIMITER_OUTPUT_SIZE * WIRE_MAX_OUTPUT_CHANNELS

/// The wiring record's input block byte.
struct InputBlocks: Equatable {
    var spdifCount: Int
    var spdifOn: Bool
    var i2sOn: Bool

    init(_ raw: UInt8) {
        spdifCount = Int(raw & 0x03) + 1
        spdifOn = raw & 0x04 != 0
        i2sOn = raw & 0x08 != 0
    }
}

/// Bytes per WireCrosspoint (enabled, phase_invert, reserved[2], gain_db).
let WIRE_CROSSPOINT_SIZE: Int           = 8
/// Bytes per WireBandParams (matches firmware EqParamPacket layout).
let WIRE_BAND_PARAMS_SIZE: Int          = 16
/// Crossover bands per channel in the wire layout.
let WIRE_MAX_XOVER_BANDS: Int           = 4
/// Max matrix inputs (RP2350) and the stereo base count.
let MAX_MATRIX_INPUTS: Int              = 8
let BASE_MATRIX_INPUTS: Int             = 2

// Buffer statistics request codes

// Volume Leveller request codes
// Channel masks (V18): 2 bytes [detector_mask, apply_mask], bit k = input channel k

// Per-channel preamp request codes

// Per-band bypass request codes (firmware 1.1.4+)

// User volume request codes — vendor-channel access to the same field
// the UAC1 host slider drives (audio_state.volume).  Applies regardless
// of input source so SPDIF/I2S playback honours user-perceived volume
// changes (and loudness compensation tracks them).
// Range: float dB, clamped to [-CENTER_VOLUME_INDEX, 0] = [-60, 0] dB.
let USER_VOLUME_MIN_DB: Float          = -60.0
let USER_VOLUME_MAX_DB: Float          = 0.0

// Input source switching request codes
// REQ_SET/GET_SPDIF_RX_PIN are indexed since firmware v1.1.5: wValue high byte
// selects the S/PDIF input (0..2), low byte is the GPIO.  A bare pin in wValue
// (high byte 0) still addresses input 1, so older callers keep working.  The
// SET is hot-swappable while the input is active (no OUTPUT_ACTIVE rejection).
// Multiple-S/PDIF-input commands (firmware v1.1.5+).  STALL on older firmware,
// which the app treats as "single S/PDIF input only".
// IN, 2 + count bytes: count, enable_mask, then one GPIO per input.  Firmware
// that predates the fourth input answers with 5 bytes rather than 6, so read
// the count and treat the pin list as short rather than assuming a fixed size.

// Input source enum values (payload of 0xE0 / response of 0xE1, and
// WireInputConfig byte 0).  Value 3 is the 8-channel ADAT input (RP2350 only);
// values 4/5/6 are the three optional S/PDIF inputs.
let INPUT_SOURCE_USB: Int    = 0
let INPUT_SOURCE_SPDIF: Int  = 1
let INPUT_SOURCE_I2S: Int    = 2
let INPUT_SOURCE_ADAT: Int   = 3
let INPUT_SOURCE_SPDIF2: Int = 4
let INPUT_SOURCE_SPDIF3: Int = 5
let INPUT_SOURCE_SPDIF4: Int = 6
let INPUT_SOURCE_MAX: Int    = INPUT_SOURCE_SPDIF4   // highest wired source
// The Bluetooth sink, radio builds only.  It sits past INPUT_SOURCE_MAX so the
// S/PDIF sources stay contiguous; selectable only while RADIO.WL_SOURCES has it on.
let INPUT_SOURCE_BLUETOOTH: Int = 7
// AirPlay, RP2350 images built with it only; selectable only while its RADIO.WL_SOURCES
// row is on.  Past INPUT_SOURCE_NAME_SLOTS, so the firmware has no name for it.
let INPUT_SOURCE_AIRPLAY: Int = 8
// VBAN, in the same images as AirPlay and gated the same way (its row is RADIO.WL_SOURCES 2).
// No name slot either.
let INPUT_SOURCE_VBAN: Int = 9

// S/PDIF input inventory: input 1 is always present; inputs 2/3/4 are optional
// and disabled by default.  Default RX GPIOs are 5 / 20 / 21 / 22.  This is the
// count the app is built for; the live count comes from the device (0xEF byte 0)
// so a three-input firmware still drives the UI correctly.
let SPDIF_RX_NUM_INPUTS: Int         = 4
let SPDIF_RX_PIN_DEFAULTS: [UInt8]   = [5, 20, 21, 22]

// I2S input request codes (firmware wire format V12+).  See
// Documentation/Features/i2s_input_spec.md.  The SET pin command is an
// IN-direction transfer carrying the pin in wValue and returning a
// PIN_CONFIG_* status byte (same shape as REQ_SET_SPDIF_RX_PIN).

// I2S input defaults and rate table.  The wire/preset encoding stores the
// rate as an enum (0/1/2); vendor SET/GET commands use Hz.
let I2S_RX_PIN_DEFAULT: UInt8         = 1
/// Default I2S RX data GPIO per stereo pair (0..3).  Pairs 1..3 are placeholders
/// that must be wired to the user's ADC(s); pair 0 matches I2S_RX_PIN_DEFAULT.
let I2S_RX_PIN_DEFAULTS: [UInt8]      = [1, 2, 3, 4]
/// Max I2S stereo pairs / channels per platform (RP2350 = 4 pairs / 8 ch).
let I2S_RX_MAX_PAIRS_RP2350: Int      = 4
let I2S_INPUT_RATES_HZ: [UInt32]      = [44100, 48000, 96000]

/// Map the wire rate enum (0/1/2) to Hz; out-of-range falls back to 48 kHz.
func i2sRateEnumToHz(_ raw: UInt8) -> UInt32 {
    Int(raw) < I2S_INPUT_RATES_HZ.count ? I2S_INPUT_RATES_HZ[Int(raw)] : 48000
}

/// Map Hz to the wire rate enum (0/1/2); unknown rates fall back to 48 kHz (1).
func i2sRateHzToEnum(_ hz: UInt32) -> UInt8 {
    UInt8(I2S_INPUT_RATES_HZ.firstIndex(of: hz) ?? 1)
}

// I2S clock-slave input mode (firmware wire format V18+).  See
// Documentation/Features/i2s_slave_input_spec.md.  In SLAVE mode an external
// master drives BCK/LRCLK (DSPi's clock pins become inputs) and the rate is
// auto-detected; in MASTER mode (default) DSPi drives the clocks and the app
// picks the rate.  The mode is only meaningful while the input source is I2S.

let I2S_CLOCK_MODE_MASTER: UInt8    = 0
let I2S_CLOCK_MODE_SLAVE: UInt8     = 1

// I2S clock-pin mode (firmware clock_pins_spec.md).  UNIFIED (default, legacy)
// shares one BCK/LRCLK pair for both master and slave clocking; SPLIT routes
// the slave role to its own pair (`i2sBckPinSlave`), so a board can wire both
// roles to separate connectors.  The slave pair is dormant (constrains nothing)
// in UNIFIED mode; in SPLIT both pairs are reserved.  Set/read via 0xFE/0xFF;
// the slave pair GPIO is set/read via REQ_SET/GET_I2S_BCK_PIN with role 1.

let I2S_CLOCK_PIN_MODE_UNIFIED: UInt8 = 0
let I2S_CLOCK_PIN_MODE_SPLIT: UInt8   = 1

// DAC hardware-mute request codes (firmware V10+ wire format).  SET takes
// a 16-byte DacHwMuteConfig OUT payload; GET returns 16 bytes; TEST is a
// fire-and-forget command that asserts mute for ~1 s.  See
// `dac_hardware_mute_spec.md`.

let DAC_HW_MUTE_PIN_NONE: UInt8       = 0xFF
let DAC_HW_MUTE_HOLD_MIN_MS: UInt16   = 1
let DAC_HW_MUTE_HOLD_MAX_MS: UInt16   = 500
let DAC_HW_MUTE_RELEASE_MIN_MS: UInt16 = 0
let DAC_HW_MUTE_RELEASE_MAX_MS: UInt16 = 500

// LG Sound Sync request codes (firmware V8+ wire format)
// SET payload: 1 byte (0=off, anything else=on).
// GET_ENABLE returns: 1 byte.
// GET_STATUS returns: 16-byte LgSoundSyncStatus (enabled, present,
// volume 0..100 / 0xFF, muted, 12 reserved).

// Note: REQ_SET_SPDIF_RX_PIN (0xE4) reuses PIN_CONFIG_* status codes (0x00-0x04)

// External control interface request codes (UART / I2C target).  See
// Documentation/Features/control_interfaces_spec.md.  The two SET-config
// commands are USB-only (rejected over UART/I2C); the GET-config and status
// readbacks are available on every transport.  SET is an OUT transfer carrying
// the 8-byte config; its PIN_CONFIG_* outcome is read back via the last-status
// bytes of REQ_GET_CTRL_IFACE_STATUS (0xF9).

// Control-interface defaults (control_interfaces_spec.md §2.2).  Both ship
// disabled; these are the pin/baud/address values a fresh flash populates.
let UART_CTRL_TX_PIN_DEFAULT: UInt8    = 16
let UART_CTRL_RX_PIN_DEFAULT: UInt8    = 17
let UART_CTRL_BAUD_DEFAULT: UInt32     = 115200
let UART_CTRL_BAUD_MIN: UInt32         = 9600
let UART_CTRL_BAUD_MAX: UInt32         = 1000000
let I2C_CTRL_SDA_PIN_DEFAULT: UInt8    = 18
let I2C_CTRL_SCL_PIN_DEFAULT: UInt8    = 19
let I2C_CTRL_ADDR_DEFAULT: UInt8       = 0x42
let I2C_CTRL_ADDR_MIN: UInt8           = 0x08
let I2C_CTRL_ADDR_MAX: UInt8           = 0x77
/// Current external wire-protocol version (CtrlIfaceStatus.proto_version).
let CTRL_IFACE_PROTO_VERSION: UInt8    = 1
/// A curated set of common UART baud rates to offer in the picker (all within
/// the 9600..1000000 range the firmware accepts).
let UART_CTRL_BAUD_CHOICES: [UInt32]   = [9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600, 1000000]

// Change-notification source tags for control commands arriving over the
// external transports (control_interfaces_spec.md §2.5).  Mirrors PARAM_SRC_*
// used by the notification endpoint.
let PARAM_SRC_UART: UInt8              = 8
let PARAM_SRC_I2C: UInt8               = 9
/// A write that arrived over the radio's UDP control port.
let PARAM_SRC_UDP: UInt8               = 10
let PARAM_SRC_BLE: UInt8               = 11
let PARAM_SRC_AUTOMATION: UInt8        = 12

// Control Surfaces (user-wired physical controls and indicators).  See
// Documentation/Features/control_surfaces_spec.md.  Buttons, toggle switches,
// potentiometers, rotary encoders, and indicator LEDs on spare GPIOs, each
// bound to one firmware parameter.  Config is device-global and stored by the
// device itself, configured over USB.  SET is
// deferred: the outcome is polled back via REQ_GET_CS_STATUS.

// Change-notification source tag for parameter changes a physical control
// makes (spec §7.3); mirrors the firmware ParamSource enum.
let PARAM_SRC_GPIO: UInt8              = 5
/// A change the firmware made on its own, such as a linked channel following another.
let PARAM_SRC_INTERNAL: UInt8          = 6

// Capability format version 17
// (spec §"Wire reference" / §11): v2 grew the binding 16 -> 24 bytes, the
// noun descriptor 8 -> 12, added per-slot names; v3 adds the IR remote receiver
// component with a learned-command table.  The caps header is 40 bytes (8 types + max_ir_commands tail).  v4
// changes no structure: it adds nouns 35-48 (stereo upmixer, psychoacoustic
// bass, per-output delay, preset reload) and the CS_UNIT_MS unit.  v5 is
// enum-only (UPMIX_CENTER_MODE gains Off = 2).  v6 raises the IR command table
// 8 -> 16 sub-slots, which widens the status packet 32 -> 41 bytes (see
// CsStatusPacket); the caps header is unchanged but max_ir_commands reads 16.
// v7 changes no structure either: it appends nouns 49-50, the loudness
// reference SPL and intensity.  v8 keeps every structure size but carves
// on_delay/off_delay out of the binding's reserved2 tail (indicator condition
// timing) and appends noun 51, INPUT_LEVEL_MAX.  v9 leaves CsBinding,
// IrCommand and CsStatusPacket byte-identical and adds a whole second surface
// alongside them: macros, noun 52, and the caps header's former reserved bytes
// (max_macros / max_macro_steps).  v10-v13 add the I2C display bundle
// (see control_surfaces_display_spec.md), v14-v16 append the subharmonic
// synthesizer nouns and widen three of their ranges.  v17 never shipped; v18
// adds the auxiliary output component types (CS_TYPE_AUX_OUT / _PWM, commands
// 0x04-0x07, nouns 68-69; see control_surfaces_aux_spec.md) and v19 the tube
// preamp nouns 70-73.  v20 adds the output limiter nouns 74-78 and the
// CS_UNIT_MS_LOG unit, v21 the PRESET_SAVE trigger noun 79, and v22 the
// OUTPUT_LATENCY enum noun 80.  v23-v26 add the radio nouns 81-106 and
// CS_UNIT_KBPS.  v27 puts a channel mask in every record and a label on every
// display page, on new command numbers; see
// control_surfaces_channel_selection_plan.md.  v28 adds the automation triggers
// beside the macros and nouns 107-110; see automations_spec.md.  v29 adds the
// tone nouns 111-114.

// Macro commands (caps v9).  Same conventions as the rest of the feature: SETs
// are deferred and polled back through REQ_GET_CS_STATUS.  A whole 132-byte CsMacro exceeds the 64-byte vendor SET buffer,
// so a macro is written as a header plus one SET per step.

// I2C display commands (caps v10; display spec §2.4).  Same
// conventions as the rest of the feature, reported with `lastSlot` 0x50 for
// the config and 0x50 | page for a page.

// Auxiliary outputs (caps v18; control_surfaces_aux_spec.md).  An output is a
// CS_TYPE_AUX_OUT / CS_TYPE_AUX_PWM binding that owns its GPIO, so its pin,
// name and boot behaviour travel in the ordinary binding and name SETs.  Only
// the two live values have commands, keyed by binding slot; both apply in the
// firmware's handler with no flash write, so a front-panel toggle never stalls
// the audio clocks.  On USB a rejected write is acknowledged and reported only
// through REQ_GET_CS_STATUS (CS_STATUS_INVALID_AUX).

// Status codes (0x10+).  0x00-0x05 reuse the shared PIN_CONFIG_* namespace
// above; these extend it.  Returned in CsStatusPacket.lastStatus / slotStatus[].
let CS_STATUS_INVALID_SLOT: UInt8    = 0x10   // slot index >= 16 (IR sub-slot >= 16)
let CS_STATUS_INVALID_TYPE: UInt8    = 0x11   // type >= CS_TYPE_COUNT
let CS_STATUS_INVALID_NOUN: UInt8    = 0x12   // noun >= CS_NOUN_COUNT
let CS_STATUS_INVALID_ACTION: UInt8  = 0x13   // action not allowed for this type+noun (incl. platform-disabled noun)
let CS_STATUS_INVALID_VALUE: UInt8   = 0x14   // value/step/range out of bounds, unknown flags, misused ACCEL/REPEAT, non-zero reserved
let CS_STATUS_PIN_NOT_ADC: UInt8     = 0x15   // a pot on a non-ADC GPIO
let CS_STATUS_PENDING: UInt8         = 0x16   // SET accepted, main-loop apply not yet run (poll again)
let CS_STATUS_INVALID_TARGET: UInt8  = 0x17   // target/index out of range for the noun (or non-zero on untargeted)
let CS_STATUS_INVALID_EVENT: UInt8   = 0x18   // bad event, event on a non-button, or MOMENTARY/REPEAT on a non-press event
let CS_STATUS_PWM_CONFLICT: UInt8    = 0x19   // PWM LED collides with another on the same slice+channel
let CS_STATUS_EVENT_IN_USE: UInt8    = 0x1A   // another button binding already has this GPIO+event pair
let CS_STATUS_BUSY: UInt8            = 0x1B   // SET dropped; a previous SET of the same kind, or a discard, is still queued
let CS_STATUS_IR_IN_USE: UInt8       = 0x1D   // another slot already holds the IR component (one receiver per device)
let CS_STATUS_NO_IR: UInt8           = 0x1E   // learn was armed with no live CS_TYPE_IR binding
let CS_STATUS_INVALID_MACRO: UInt8   = 0x20   // bad macro index or step_count
let CS_STATUS_INVALID_STEP: UInt8    = 0x21   // macro step record invalid
let CS_STATUS_DISPLAY_IN_USE: UInt8  = 0x22   // another slot already holds the display (one per device)
let CS_STATUS_PIN_NOT_I2C: UInt8     = 0x23   // SDA/SCL are not a valid same-instance pair
let CS_STATUS_I2C_IN_USE: UInt8      = 0x24   // that I2C instance belongs to the control interface
let CS_STATUS_INVALID_PAGE: UInt8    = 0x25   // display config or page record invalid
let CS_STATUS_INVALID_AUX: UInt8     = 0x26   // target slot is not an aux output (or not a dimmable one for the level noun)
let CS_STATUS_INVALID_TRIGGER: UInt8 = 0x27   // automation event, condition or flag invalid
let CS_STATUS_CONDITION_FALSE: UInt8 = 0x28   // a gated manual run was refused by its conditions
/// Not a device status: the SET itself was refused because the macro has a USB-only step.
let CS_STATUS_WIRED_ONLY: UInt8 = 0xFE

// Limits / sentinels (spec §2).
let CS_MAX_BINDINGS: Int       = 16
let CS_MAX_IR_COMMANDS: Int    = 16   // IR command sub-slots per device, caps v6 (spec §2.4)
let CS_NAME_LEN: Int           = 32   // per-slot name buffer, NUL-terminated (spec §3.4)
let CS_GPIO_UNUSED: UInt8      = 0xFF
let CS_CONFIG_VERSION: UInt8   = 3    // CsFlashConfig.version (binding table)
let CS_IR_CONFIG_VERSION: UInt8 = 3   // CsIrConfig.version (IR command table)
/// REQ_GET_CS_STATUS response length: 41 bytes since caps v6 (16 IR sub-slots).
/// Older firmware short-reads it (32 bytes for caps v3-v5, 22 pre-v3) and
/// CsStatusPacket parses whichever of the three layouts comes back.
let CS_STATUS_LEN: UInt16      = 41
/// `lastSlot` high bit marks an IR sub-slot outcome: 0x80 | sub-slot.
let CS_LAST_SLOT_IR_FLAG: UInt8 = 0x80
/// `lastSlot` tag for a macro header or step outcome: 0x60 | macro.
let CS_LAST_SLOT_MACRO_FLAG: UInt8 = 0x60
/// `lastSlot` tag for an automation trigger outcome: 0x70 | automation.
let CS_LAST_SLOT_AUTO_FLAG: UInt8 = 0x70
/// `lastSlot` for the display: 0x50 bare for the config, 0x50 | page for a page.
let CS_LAST_SLOT_DISPLAY_FLAG: UInt8 = 0x50

// Macro limits (caps v9).  The device reports its own in the
// caps header (`maxMacros` / `maxMacroSteps`); these are the wire
// maxima the app allocates for, mirroring the firmware's frozen table sizes.
let CS_MAX_MACROS: Int      = 8
let CS_MAX_MACRO_STEPS: Int = 8
/// First caps version whose records carry a channel mask.  Decides how every
/// stored record is read, in a backup as well as on a device.
let CS_CHANNEL_MASK_CAPS: UInt8 = 27
let CS_MACRO_CONFIG_VERSION: UInt8 = 2   // CsMacroConfig.version
/// `REQ_CS_MACRO_FIRE` wValue that cancels the running macro instead of firing.
let CS_MACRO_FIRE_CANCEL: UInt16 = 0xFFFF
/// Wire sizes for the v9 records, used for the GET lengths.
let CS_MACRO_LEN: UInt16        = 132
let CS_MACRO_HEADER_LEN: UInt16 = 36
let CS_MACRO_STEP_LEN: UInt16   = 12
let CS_EXT_STATUS_LEN: UInt16   = 12

// Automations (caps v28; automations_spec.md).  Automation n fires macro n, so
// there are CS_MAX_MACROS of them.
let CS_AUTOMATION_CAPS: UInt8   = 28
let CS_AUTO_MAX_EVENTS: Int     = 3
let CS_AUTO_MAX_CONDITIONS: Int = 3
let CS_AUTO_TRIGGER_LEN: UInt16 = 54
let CS_AUTO_STATUS_LEN: UInt16  = 24
/// `CsAutoTerm.op`.  EQ and NE take bool and enum nouns, GE and LT continuous ones.
let CS_AUTO_OP_NONE: UInt8 = 0
let CS_AUTO_OP_EQ: UInt8   = 1
let CS_AUTO_OP_NE: UInt8   = 2
let CS_AUTO_OP_GE: UInt8   = 3
let CS_AUTO_OP_LT: UInt8   = 4
/// `CsAutoTrigger.flags`.  ENABLED is refused without at least one event.
let CS_AUTO_FLAG_ENABLED: UInt8      = 0x01
let CS_AUTO_FLAG_GATE_MANUAL: UInt8  = 0x02
let CS_AUTO_FLAG_FIRE_AT_BOOT: UInt8 = 0x04
let CS_AUTO_FLAG_ALL_EVENTS: UInt8   = 0x08
/// The release delay the firmware uses for a stored 0.
let CS_AUTO_RELEASE_DEFAULT_SECONDS: Float = 2
/// The hold-off a new automation starts with, in 10 ms units.
let CS_AUTO_HOLD_OFF_DEFAULT: UInt16 = 50
/// CS.AUTO_ARM values.
let CS_AUTO_ARM_OFF: UInt8   = 0
let CS_AUTO_ARM_ON: UInt8    = 1
let CS_AUTO_ARM_RESET: UInt8 = 2   // arm, and clear every breaker trip

let CS_DISPLAY_CFG_LEN: UInt16      = 12   // the SET payload
let CS_DISPLAY_PAGE_LEN: UInt16     = 24
let CS_DISPLAY_STATUS_LEN: UInt16   = 8

// I2C display (caps v10; display spec §1).
let CS_MAX_DISPLAY_PAGES: Int = 16
/// Longest custom page label in UTF-8 bytes; the wire field adds a NUL.
let CS_PAGE_LABEL_MAX: Int = 18

// Auxiliary outputs (caps v18; aux spec 2.2 / 3.3).  One output per binding
// slot, so the wire maximum is CS_MAX_BINDINGS and needs no constant of its own.
/// Levels are 8.8 percent; the firmware clamps above 100 %.
let CS_AUX_LEVEL_MAX_Q8: UInt16 = 25600

/// `CsBinding.extras` bits on an aux slot.  Both boot modes come up from
/// BOOT_ON and `value`; BOOT_SAVED only makes a save rewrite those from the
/// live values first.  There is deliberately no "remember on every change": a
/// flash write freezes the audio clocks for about 44 ms (aux spec 4).
let CS_AUX_X_BOOT_ON: UInt8    = 0x01   // boot with the output on
let CS_AUX_X_BOOT_SAVED: UInt8 = 0x02   // the live flag / level is what the output starts with
let CS_AUX_X_LINEAR: UInt8     = 0x04   // AUX_PWM: linear duty instead of the squared perceptual curve
let CS_AUX_X_MASK: UInt8       = 0x07

// Display models - CsBinding.index on a CS_TYPE_DISPLAY slot.  Wire and flash
// persistent, so these are never renumbered.  Geometry and bus speed are fixed
// per model by the firmware driver.
let CS_DISP_MODEL_NONE: Int           = 0
let CS_DISP_MODEL_LCD1602: Int        = 1
let CS_DISP_MODEL_LCD2004: Int        = 2
let CS_DISP_MODEL_CHAR_OLED_16X2: Int = 3
let CS_DISP_MODEL_CHAR_OLED_20X2: Int = 4
let CS_DISP_MODEL_CHAR_OLED_20X4: Int = 5
let CS_DISP_MODEL_SSD1306_128X64: Int = 6
let CS_DISP_MODEL_SSD1306_128X32: Int = 7
let CS_DISP_MODEL_SH1106_128X64: Int  = 8
let CS_DISP_MODEL_COUNT: Int          = 9

/// Scroll time per column of a text page when `CsDisplayCfg.scrollStep` is 0.
let CS_DISPLAY_SCROLL_DEFAULT_MS = 350

/// Display home-content mode (`CsDisplayCfg.mode`).
let CS_DMODE_FIXED: UInt8          = 0   // show cfg.homePage
let CS_DMODE_CYCLE_SELECTED: UInt8 = 1   // rotate the active pages at cfg.dwell
let CS_DMODE_CYCLE_ALL: UInt8      = 2   // rotate every displayable noun

/// `CsDisplayCfg.flags`.
let CS_DCFG_OVERLAY_ANY: UInt8 = 0x01   // the pop-up also covers unconfigured changes
let CS_DCFG_EDIT_GATED: UInt8  = 0x02   // PAGE_VALUE adjusts only while edit is armed
/// Per-line horizontal alignment (caps v11; display spec 5.1): two 2-bit
/// CS_DALIGN_* fields packed into the same flags byte.  A pre-v11 device
/// rejects the config outright if either is non-zero, so both stay 0 there.
let CS_DCFG_LABEL_ALIGN: UInt8 = 0x0C
let CS_DCFG_VALUE_ALIGN: UInt8 = 0x30
let CS_DCFG_LABEL_ALIGN_SHIFT: UInt8 = 2
let CS_DCFG_VALUE_ALIGN_SHIFT: UInt8 = 4

/// A line's horizontal alignment.  Encoding 3 is reserved and rejected.
let CS_DALIGN_LEFT: UInt8   = 0
let CS_DALIGN_CENTRE: UInt8 = 1
let CS_DALIGN_RIGHT: UInt8  = 2

/// `CsDisplayPage.flags`.
let CS_DPAGE_ACTIVE: UInt8 = 0x01   // slot in use (an all-zero record is empty)
let CS_DPAGE_LARGE: UInt8  = 0x04   // pixel-doubled value on graphic OLEDs
/// Level bar for the value (caps v13; display spec 5.2).  Continuous nouns
/// only: the bar plots the value inside the noun's own range, which a bool or
/// an enum has none of, and the firmware rejects the page if one carries it.
let CS_DPAGE_BAR: UInt8    = 0x08
/// Volume, sample format and states on one screen (caps v31; display spec 5.5).
/// Volume pages only.  A display other than a 128x64 OLED draws the plain page.
let CS_DPAGE_OVERVIEW: UInt8 = 0x10
let CS_DPAGE_METERS: UInt8   = 0x20   // two input level bars; refused without OVERVIEW
let CS_DISPLAY_OVERVIEW_CAPS: UInt8 = 31

/// `CsDisplayStatus.initState`.
let CS_DISP_STATE_DOWN: UInt8   = 0
let CS_DISP_STATE_INIT: UInt8   = 1
let CS_DISP_STATE_LIVE: UInt8   = 2
let CS_DISP_STATE_ERROR: UInt8  = 3
/// `CsDisplayStatus.flags`.
let CS_DISP_FLAG_OVERLAY: UInt8 = 0x01
let CS_DISP_FLAG_EDIT: UInt8    = 0x02
/// `CsDisplayStatus.currentPage` when nothing (or a synthesized overlay) shows.
let CS_DISPLAY_PAGE_NONE: UInt8 = 0xFF

/// The dwell floor the firmware enforces in either cycle mode (0.1 s units).
let CS_DISPLAY_MIN_DWELL: UInt16 = 10

/// Display model names, indexed by `CS_DISP_MODEL_*`.
func csDisplayModelName(_ model: Int) -> String {
    switch model {
    case CS_DISP_MODEL_LCD1602:        return "LCD 16x2 (HD44780)"
    case CS_DISP_MODEL_LCD2004:        return "LCD 20x4 (HD44780)"
    case CS_DISP_MODEL_CHAR_OLED_16X2: return "Character OLED 16x2"
    case CS_DISP_MODEL_CHAR_OLED_20X2: return "Character OLED 20x2"
    case CS_DISP_MODEL_CHAR_OLED_20X4: return "Character OLED 20x4"
    case CS_DISP_MODEL_SSD1306_128X64: return "OLED 128x64 (SSD1306)"
    case CS_DISP_MODEL_SSD1306_128X32: return "OLED 128x32 (SSD1306)"
    case CS_DISP_MODEL_SH1106_128X64:  return "OLED 128x64 (SH1106)"
    default:                           return "Model \(model)"
    }
}

/// The address a model uses when `CsBinding.value` is 0.
func csDisplayDefaultAddress(_ model: Int) -> UInt8 {
    (model == CS_DISP_MODEL_LCD1602 || model == CS_DISP_MODEL_LCD2004) ? 0x27 : 0x3C
}

/// True for the 128x64 OLEDs, the only models with room for the overview.
func csDisplayFitsOverview(_ model: Int) -> Bool {
    model == CS_DISP_MODEL_SSD1306_128X64 || model == CS_DISP_MODEL_SH1106_128X64
}

/// True for the graphic OLEDs, the only models with a large font to render.
func csDisplayIsGraphic(_ model: Int) -> Bool {
    model >= CS_DISP_MODEL_SSD1306_128X64
}

/// A macro step's `pre_delay` is in 10 ms units, unlike the binding's 0.1 s
/// indicator delays - the sequencer needs finer grain for timed sequences.
/// Encodes seconds, saturating at the uint16 field's 655.35 s.
let CS_STEP_DELAY_MAX_SECONDS: Float = Float(UInt16.max) / 100
func csEncodeStepDelay(_ seconds: Float) -> UInt16 {
    let units = (seconds * 100).rounded()
    if !(units > 0) { return 0 }   // also catches NaN
    return units >= Float(UInt16.max) ? UInt16.max : UInt16(units)
}
func csDecodeStepDelay(_ raw: UInt16) -> Float { Float(raw) / 100 }

/// Actions a macro step may carry (macros spec §2.3).  A step is a
/// stripped button press, so it gets the button repertoire minus MOMENTARY
/// (nothing holds it) and minus the indicator actions.
let CS_MACRO_STEP_ACTIONS: [Int] = [CS_ACT_SET, CS_ACT_TOGGLE, CS_ACT_INC, CS_ACT_DEC, CS_ACT_TRIGGER]
/// ADC-capable GPIOs (ADC0..2 on both platforms) - the only pins a
/// potentiometer may occupy.  GPIO 29 (VSYS/3 monitor) is excluded.

// CsType (component wired up).  Append-only; index into the caps type table.
let CS_TYPE_NONE: Int     = 0
let CS_TYPE_BUTTON: Int   = 1
let CS_TYPE_SWITCH: Int   = 2
let CS_TYPE_POT: Int      = 3
let CS_TYPE_ENCODER: Int  = 4
let CS_TYPE_LED: Int      = 5
let CS_TYPE_LED_PWM: Int  = 6   // hardware-PWM-dimmed LED (IND_LEVEL meter)
let CS_TYPE_IR: Int       = 7   // IR remote receiver (container: one pin + learned command sub-slots)
let CS_TYPE_DISPLAY: Int  = 8   // I2C character/OLED display (container: SDA + SCL, model, address)
let CS_TYPE_AUX_OUT: Int  = 9   // auxiliary on/off output (container: one output pin; caps v18)
let CS_TYPE_AUX_PWM: Int  = 10  // auxiliary dimmable output (container: one PWM pin; caps v18)

// CsNoun (firmware parameter driven or shown).  Append-only (v2 = 35 nouns,
// v4 = 49, v7 = 51); the app reads the live count and per-noun descriptors from
// the caps, so these are only used by the display-label helpers.
let CS_NOUN_USER_VOLUME: Int       = 0
let CS_NOUN_MASTER_VOLUME: Int     = 1
let CS_NOUN_USER_MUTE: Int         = 2
let CS_NOUN_LOUDNESS: Int          = 3
let CS_NOUN_CROSSFEED: Int         = 4
let CS_NOUN_LEVELLER: Int          = 5
let CS_NOUN_PRESET: Int            = 6
let CS_NOUN_INPUT_SOURCE: Int      = 7
let CS_NOUN_CLIP: Int              = 8
let CS_NOUN_EQ_BYPASS: Int         = 9
let CS_NOUN_LG_SYNC: Int           = 10
let CS_NOUN_CROSSFEED_PRESET: Int  = 11
let CS_NOUN_CROSSFEED_ITD: Int     = 12
let CS_NOUN_LEVELLER_AMOUNT: Int   = 13
let CS_NOUN_LEVELLER_SPEED: Int    = 14
let CS_NOUN_LEVELLER_LOOKAHEAD: Int = 15
let CS_NOUN_PREAMP: Int            = 16
let CS_NOUN_OUTPUT_GAIN: Int       = 17
let CS_NOUN_OUTPUT_MUTE: Int       = 18
let CS_NOUN_OUTPUT_ENABLE: Int     = 19
let CS_NOUN_FILTER_FREQ: Int       = 20
let CS_NOUN_FILTER_GAIN: Int       = 21
let CS_NOUN_FILTER_Q: Int          = 22
let CS_NOUN_FILTER_TYPE: Int       = 23
let CS_NOUN_FILTER_BYPASS: Int     = 24
let CS_NOUN_SIGGEN: Int            = 25
let CS_NOUN_DAC_MUTE_TEST: Int     = 26
let CS_NOUN_CLIP_CH: Int           = 27
let CS_NOUN_LEVEL: Int             = 28
let CS_NOUN_SPDIF_LOCK: Int        = 29
let CS_NOUN_SAMPLE_RATE: Int       = 30
let CS_NOUN_USB_STREAMING: Int     = 31
let CS_NOUN_ADAT_ACTIVE: Int       = 32
let CS_NOUN_LG_PRESENT: Int        = 33
let CS_NOUN_LG_MUTED: Int          = 34
// Caps v4 additions (spec §11.4).  The six upmixer nouns are RP2350-only: on
// RP2040 their descriptor action masks read 0, like ADAT_ACTIVE.
let CS_NOUN_UPMIX: Int             = 35
let CS_NOUN_UPMIX_CENTER_MODE: Int = 36
let CS_NOUN_UPMIX_SURROUND_MODE: Int = 37
let CS_NOUN_UPMIX_STRENGTH: Int    = 38
let CS_NOUN_UPMIX_WIDTH: Int       = 39
let CS_NOUN_UPMIX_PRESENCE: Int    = 40
let CS_NOUN_PSYBASS: Int           = 41
let CS_NOUN_PSYBASS_CUTOFF: Int    = 42
let CS_NOUN_PSYBASS_HARMONICS: Int = 43
let CS_NOUN_PSYBASS_DRIVE: Int     = 44
let CS_NOUN_PSYBASS_CHARACTER: Int = 45
let CS_NOUN_PSYBASS_ORIGINAL: Int  = 46
let CS_NOUN_OUTPUT_DELAY: Int      = 47
let CS_NOUN_PRESET_RELOAD: Int     = 48
// Caps v7 additions (spec §11.1).  Intensity binds over 0..127 % only: the
// vendor command takes 0..200 %, but 8.8 percent cannot encode more in an int16.
let CS_NOUN_LOUDNESS_SPL: Int       = 49
let CS_NOUN_LOUDNESS_INTENSITY: Int = 50
// Caps v8 addition (spec §11.1): the loudest channel of the active input,
// read-only over -60..0 dB.  Untargeted - it answers "is anything playing?"
// for the whole source, which is what an amplifier trigger needs.
let CS_NOUN_INPUT_LEVEL_MAX: Int    = 51
// Caps v9 addition (macros spec §1.4): an enum of `maxMacros` positions.
// SET fires macro `value`; IND_EQUALS lights while it runs.  The live read is
// the running macro's index, or 255 when idle - which matches no comparand, so
// an idle sequencer leaves every macro LED dark.
let CS_NOUN_MACRO: Int              = 52
// Caps v10 additions (display spec §4).  The three display nouns are no-ops
// without a live display component, so they are valid to configure in advance.
let CS_NOUN_CPU_LOAD: Int           = 53   // continuous percent 0..100, read-only
let CS_NOUN_DISPLAY_PAGE: Int       = 54   // enum: which page is shown (steps skip empty slots)
let CS_NOUN_DISPLAY_EDIT: Int       = 55   // bool: editing of the shown page is armed
let CS_NOUN_PAGE_VALUE: Int         = 56   // virtual: adjusts whatever the display is showing
// Caps v14 additions (subharmonic synth spec §3).  The output mask, the headroom
// reading and the sub meter stay host-only: none is a front-panel control.
let CS_NOUN_SUBHARM: Int            = 57   // bool: subharmonic synthesizer enable
let CS_NOUN_SUBHARM_LOW: Int        = 58   // continuous dB -30..+12 (24-36 Hz band)
let CS_NOUN_SUBHARM_HIGH: Int       = 59   // continuous dB -30..+12 (36-56 Hz band)
let CS_NOUN_SUBHARM_BOOST: Int      = 60   // continuous dB 0..+6 (LF boost bell)
// Caps v15 additions (subharmonic synth spec §3): the third band, selectivity,
// the ceiling, the pair link and the monitoring solo.  The hold noun's
// front-panel span stops at 127 ms because the caps table encodes ranges as
// signed 8.8 fixed point; REQ_SET_SUBHARM_HOLD itself still takes 50..400 ms.
let CS_NOUN_SUBHARM_TOP: Int        = 61   // continuous dB -30..+12 (56-80 Hz band)
let CS_NOUN_SUBHARM_SELECT: Int     = 62   // enum: 0 all, 1 percussive, 2 sustained
let CS_NOUN_SUBHARM_DEPTH: Int      = 63   // continuous percent 0..100
let CS_NOUN_SUBHARM_HOLD: Int       = 64   // continuous ms (caps span stops at 127)
let CS_NOUN_SUBHARM_CEILING: Int    = 65   // continuous dBFS -40..0 (0 = off)
let CS_NOUN_SUBHARM_LINK: Int       = 66   // bool: link an output pair to its mono sum
let CS_NOUN_SUBHARM_SOLO: Int       = 67   // bool: monitor the synthesized sub alone
// Caps v16 changes no nouns: it only widens the three band-level nouns above
// from +6 to +12 dB, matching SUBHARM_LEVEL_MAX.  The app takes noun ranges
// from the device caps table, so nothing here gates on it.
// Caps v18 (aux spec 1.2): both nouns target the binding slot holding a
// CS_TYPE_AUX_* component; AUX_LEVEL needs the PWM kind.  Groups are rejected
// on both.
let CS_NOUN_AUX: Int                = 68   // bool: auxiliary output on/off
let CS_NOUN_AUX_LEVEL: Int          = 69   // continuous percent 0..100 (8.8, any step)
// Caps v19 (tube preamp spec §6): each dispatches through REQ_SET_TUBE_PARAM.
let CS_NOUN_TUBE: Int               = 70   // bool: tube modeller enable
let CS_NOUN_TUBE_DRIVE: Int         = 71   // continuous dB -30..24
let CS_NOUN_TUBE_TYPE: Int          = 72   // enum 0..16 (0 = Custom)
let CS_NOUN_TUBE_MIX: Int           = 73   // continuous percent 0..100 (dry/wet)
// Caps v20 (output limiter spec): every one targets an output channel.
let CS_NOUN_LIMITER: Int            = 74   // bool: output limiter enable
let CS_NOUN_LIMITER_THRESHOLD: Int  = 75   // continuous dB -30..0
let CS_NOUN_LIMITER_RELEASE: Int    = 76   // continuous ms 10..1000 (CS_UNIT_MS_LOG)
let CS_NOUN_LIMITER_LINK: Int       = 77   // enum 0..4 (0 = unlinked)
let CS_NOUN_LIMITER_GR: Int         = 78   // continuous dB 0..30, read-only gain reduction
// Caps v21: saves the live state to the active preset slot, as a host save
// does.  Trigger only, so a held button cannot repeat flash writes.
let CS_NOUN_PRESET_SAVE: Int        = 79
// Caps v22: requests an output latency option (value = option ID - 1, 0.67 to
// 8 ms).  Deferred like a host SET, so all outputs restart together.  Reads the
// requested option, not the one in force on the current source.
let CS_NOUN_OUTPUT_LATENCY: Int     = 80
// Caps v23: Bluetooth transport triggers through RADIO.BT_REMOTE.  Radio
// builds only; elsewhere their action masks read 0.
let CS_NOUN_BT_PLAY: Int            = 81
let CS_NOUN_BT_PAUSE: Int           = 82
let CS_NOUN_BT_STOP: Int            = 83
let CS_NOUN_BT_NEXT: Int            = 84
let CS_NOUN_BT_PREV: Int            = 85
let CS_NOUN_BT_PLAY_PAUSE: Int      = 86
// Caps v24: what the phone is playing.  The text nouns have no value and are
// display pages only (CS_NDF_DISPLAY); radio builds only, like the triggers.
let CS_NOUN_BT_TITLE: Int           = 87   // text
let CS_NOUN_BT_ARTIST: Int          = 88   // text
let CS_NOUN_BT_ALBUM: Int           = 89   // text
let CS_NOUN_BT_PLAYING: Int         = 90   // bool, read-only
let CS_NOUN_BT_PROGRESS: Int        = 91   // continuous percent 0..100, read-only
let CS_NOUN_BT_NOW_PLAYING: Int     = 92   // text, two lines; its bar plots BT_PROGRESS
let CS_NOUN_BT_TRACK: Int           = 93   // text, two lines
// Caps v25: the radio page.  The enables are stored settings (no MOMENTARY);
// BT_ENABLE and AIRPLAY_ENABLE can only be bound from USB.
let CS_NOUN_WIFI_STATUS: Int        = 94   // text, two lines: network name over join state
let CS_NOUN_WIFI_IP: Int            = 95   // text
let CS_NOUN_WIFI_RSSI: Int          = 96   // continuous dBm -100..-20 (CS_UNIT_DB), read-only
let CS_NOUN_WIFI_CONNECTED: Int     = 97   // bool, read-only
let CS_NOUN_WIFI_ENABLE: Int        = 98   // bool
let CS_NOUN_BT_ENABLE: Int          = 99   // bool
let CS_NOUN_AIRPLAY_ENABLE: Int     = 100  // bool, AirPlay images only
// Caps v26: the stream pages, all read-only.  BT_SIGNAL is dBm on the WIFI_RSSI
// scale (-100 means no reading).  The AirPlay two need an AirPlay image.
let CS_NOUN_BT_STREAM: Int          = 101  // text
let CS_NOUN_BT_BITRATE: Int         = 102  // continuous kbit/s 0..1000 (CS_UNIT_KBPS)
let CS_NOUN_BT_SIGNAL: Int          = 103  // continuous dBm -100..-20 (CS_UNIT_DB), read-only
let CS_NOUN_BT_BUFFER: Int          = 104  // continuous ms 1..500 (CS_UNIT_MS_LOG)
let CS_NOUN_AIRPLAY_STREAM: Int     = 105  // text
let CS_NOUN_AIRPLAY_BITRATE: Int    = 106  // continuous kbit/s 0..2000 (CS_UNIT_KBPS)
// Caps v28.
let CS_NOUN_SPDIF_FORMAT: Int       = 107  // enum, read-only: SPDIF_FORMAT_* of the active S/PDIF input
let CS_NOUN_BT_CONNECTED: Int       = 108  // bool, read-only (radio builds)
let CS_NOUN_PRESET_PREVIOUS: Int    = 109  // trigger: the last preset that differs from the active one
let CS_NOUN_AUTOMATION_ARM: Int     = 110  // bool: the global arm switch
// Caps v29.
let CS_NOUN_TONE: Int               = 111  // bool: the tone switch
let CS_NOUN_TONE_BASS: Int          = 112  // continuous dB -12..12
let CS_NOUN_TONE_TREBLE: Int        = 113  // continuous dB -12..12
let CS_NOUN_TONE_TILT: Int          = 114  // continuous dB -12..12
// Caps v30.
let CS_NOUN_TONE_MODE: Int          = 115  // enum: ToneMode
/// `CS_NOUN_MACRO` live value while no macro is running (also
/// `CsExtStatusPacket.macroRunning` when idle).
let CS_MACRO_NONE: UInt8            = 0xFF

// CsAction (operation applied).  Action bit position in the caps masks is
// (1 << action); CS_ACT_BIT(a) below builds that mask.
let CS_ACT_ADJUST: Int     = 0   // pot: absolute position maps onto a value range
let CS_ACT_STEP: Int       = 1   // encoder: +/- step per detent (enum: next/prev)
let CS_ACT_INC: Int        = 2   // button: + step per press (enum: next)
let CS_ACT_DEC: Int        = 3   // button: - step per press (enum: previous)
let CS_ACT_TOGGLE: Int     = 4   // button: invert a bool per press
let CS_ACT_SET: Int        = 5   // button: set the noun to `value` per press
let CS_ACT_FOLLOW: Int     = 6   // switch: bool tracks the switch position
let CS_ACT_TRIGGER: Int    = 7   // button: fire the noun's command (e.g. clip clear)
let CS_ACT_IND_EQUALS: Int = 8   // LED: lit while noun value == `value`
let CS_ACT_MOMENTARY: Int  = 9   // button (press): set to `value` while held, restore on release
let CS_ACT_IND_ABOVE: Int  = 10  // LED: lit while a continuous noun value >= `value`
let CS_ACT_IND_LEVEL: Int  = 11  // PWM LED: brightness follows the noun across its range

/// Action-bit mask helper: `CS_ACT_BIT(CS_ACT_STEP)` == 0x0002.
func CS_ACT_BIT(_ action: Int) -> UInt16 { UInt16(1) << UInt16(action) }

// CsBinding.flags bitfield (spec §2.2.1 / §6).
let CS_FLAG_INVERT: UInt8  = 0x01   // input active-high w/ pull-down; LED active-low
let CS_FLAG_REVERSE: UInt8 = 0x02   // pot / encoder: invert direction
let CS_FLAG_WRAP: UInt8    = 0x04   // enum STEP/INC/DEC wraps around the ends
let CS_FLAG_ACCEL: UInt8   = 0x08   // encoder only: fast rotation multiplies the step
let CS_FLAG_REPEAT: UInt8  = 0x10   // button INC/DEC on the press event: auto-repeat while held
// Multi-channel flags: both need two or more bits in `targets`, and are
// rejected on a single channel.
let CS_FLAG_MATCH_ABS: UInt8   = 0x40   // pot ADJUST drives every channel identical (default preserves offsets)
let CS_FLAG_REQUIRE_ALL: UInt8 = 0x80   // indicator needs every channel, not any (invalid on IND_LEVEL)

// CsBinding.event (buttons only; MUST be 0 for other types).  Spec §6.1.
let CS_EVENT_PRESS: UInt8  = 0   // short press
let CS_EVENT_LONG: UInt8   = 1   // held >= 500 ms
let CS_EVENT_DOUBLE: UInt8 = 2   // two taps within 350 ms

// CsNounDesc.kind values.
let CS_KIND_CONTINUOUS: UInt8 = 0   // numeric value, unit-encoded on the wire (see CS_UNIT_*)
let CS_KIND_BOOL: UInt8       = 1
let CS_KIND_ENUM: UInt8       = 2
let CS_KIND_TEXT: UInt8       = 3   // caps v24: text with no value, display pages only

// CsNounDesc.unit values (spec §2.1).  Fixes the wire encoding of
// value/range/step and the stepping law.
let CS_UNIT_NONE: UInt8    = 0   // plain integer (bool 0/1, enum 0..N-1)
let CS_UNIT_DB: UInt8      = 1   // signed 8.8 dB (1 dB = 256), linear stepping
let CS_UNIT_HZ: UInt8      = 2   // plain integer Hz, logarithmic stepping (step = 8.8 octaves)
let CS_UNIT_Q: UInt8       = 3   // 8.8 Q (0.707 = 181), logarithmic stepping (step = 8.8 octaves)
let CS_UNIT_PERCENT: UInt8 = 4   // 8.8 percent (1 % = 256), linear stepping
let CS_UNIT_MS: UInt8      = 5   // 8.8 milliseconds (1 ms = 256), linear stepping; default step 0.1 ms
let CS_UNIT_MS_LOG: UInt8  = 6   // plain integer ms, logarithmic stepping (step = 8.8 octaves); caps v20
let CS_UNIT_KBPS: UInt8    = 7   // plain integer kbit/s, linear stepping (step = 8.8 kbit/s); caps v26

/// The firmware's default step for a unit when `CsBinding.step` is 0 (spec
/// §2.1): one unit for the linear units, 1/12 octave for the log units, and
/// 0.1 ms for delay (whole-ms detents are too coarse for alignment).
func csDefaultStep(_ unit: UInt8) -> Float {
    switch unit {
    case CS_UNIT_HZ, CS_UNIT_Q, CS_UNIT_MS_LOG: return 1.0 / 12.0
    case CS_UNIT_MS:            return 0.1
    default:                    return 1.0
    }
}

/// True when a unit steps multiplicatively (its `step` operand is in octaves).
func csUnitIsLog(_ unit: UInt8) -> Bool {
    unit == CS_UNIT_HZ || unit == CS_UNIT_Q || unit == CS_UNIT_MS_LOG
}

/// Longest indicator delay the uint16 0.1 s field can hold (spec §2.2): 6553.5 s,
/// a little under two hours.
let CS_DELAY_MAX_SECONDS: Float = Float(UInt16.max) / 10

/// Wire encoding for the caps v8 indicator delays: seconds -> 0.1 s units,
/// clamped to the field's 0 .. CS_DELAY_MAX_SECONDS span.
func csEncodeDelay(_ seconds: Float) -> UInt16 {
    let tenths = (seconds * 10).rounded()
    if !(tenths > 0) { return 0 }   // also catches NaN
    return tenths >= Float(UInt16.max) ? UInt16.max : UInt16(tenths)
}

/// Inverse of `csEncodeDelay`: 0.1 s units -> seconds.
func csDecodeDelay(_ raw: UInt16) -> Float { Float(raw) / 10 }

/// Highest per-LED brightness ceiling (caps v12, spec §6.6).  The field is a
/// percentage of full duty; 0 means "unset", which is also full.
let CS_LED_BRIGHT_MAX: UInt8 = 100

// CsNounDesc.target_kind values (spec §4.4).
let CS_TARGET_NONE: UInt8      = 0
let CS_TARGET_INPUT_CH: UInt8  = 1   // target = input channel 0..N-1
let CS_TARGET_OUTPUT_CH: UInt8 = 2   // target = output channel 0..N-1
let CS_TARGET_DSP_CH: UInt8    = 3   // target = DSP channel (inputs first, then outputs)
let CS_TARGET_DSP_BAND: UInt8  = 4   // target = DSP channel, index = filter band
let CS_TARGET_AUX: UInt8       = 5   // target = binding slot 0..15 holding an aux output (caps v18)

// CsNounDesc.dflags bitfield.
let CS_NDF_DEFERRED: UInt8 = 0x01   // apply is deferred; the engine steps from a target shadow
let CS_NDF_DISPLAY: UInt8  = 0x02   // caps v24: a display page may show it although actions == 0

// CsTypeDesc.pin_class values.
let CS_PINCLASS_ANY: UInt8 = 0
let CS_PINCLASS_ADC: UInt8 = 1      // GPIO 26..28

// IrCommand.protocol values (spec §2.7).  The host treats protocol+code as an
// opaque learned pair; the names are for display/diagnostics only.
let CS_IR_PROTO_NONE: UInt8 = 0     // empty sub-slot
let CS_IR_PROTO_NEC: UInt8  = 1
let CS_IR_PROTO_RC5: UInt8  = 2
let CS_IR_PROTO_RC6: UInt8  = 3
let CS_IR_PROTO_HASH: UInt8 = 4     // timing-signature hash (any undecoded remote)

// CsStatusPacket.ir_learn_state / learn-result state values (spec §2.6 / §3.6.1).
let CS_IR_LEARN_STATE_IDLE: UInt8    = 0
let CS_IR_LEARN_STATE_ARMED: UInt8   = 1   // listening on the receiver
let CS_IR_LEARN_STATE_DONE: UInt8    = 2   // a code was captured
let CS_IR_LEARN_STATE_TIMEOUT: UInt8 = 3   // 10 s elapsed with no clean decode

/// Short display name for an IR protocol (spec §2.7).
func csIrProtocolName(_ proto: UInt8) -> String {
    switch proto {
    case CS_IR_PROTO_NEC:  return "NEC"
    case CS_IR_PROTO_RC5:  return "RC5"
    case CS_IR_PROTO_RC6:  return "RC6"
    case CS_IR_PROTO_HASH: return "Generic"
    default:               return "None"
    }
}

/// Continuous (dB) operands are signed 8.8 fixed point: 1.0 dB = 256.
func csDbToQ8(_ db: Float) -> Int16 {
    let v = (db * 256.0).rounded()
    return Int16(max(Float(Int16.min), min(Float(Int16.max), v)))
}
/// Inverse of `csDbToQ8`.
func csQ8ToDb(_ q8: Int16) -> Float { Float(q8) / 256.0 }

/// Clamp a rounded float to the Int16 range.
private func csClampInt16(_ v: Float) -> Int16 {
    Int16(max(Float(Int16.min), min(Float(Int16.max), v.rounded())))
}

/// True when a unit encodes value/range as 8.8 fixed point (dB, Q, percent,
/// ms); false for the plain-integer units (none, Hz).
func csUnitIsFixedPoint(_ unit: UInt8) -> Bool {
    unit == CS_UNIT_DB || unit == CS_UNIT_Q || unit == CS_UNIT_PERCENT || unit == CS_UNIT_MS
}

/// Encode a natural-unit value (dB / Hz / Q / percent / plain) to the wire
/// int16 per the noun's unit (spec §2.1).
func csEncodeValue(_ v: Float, unit: UInt8) -> Int16 {
    csClampInt16(csUnitIsFixedPoint(unit) ? v * 256.0 : v)
}
/// Inverse of `csEncodeValue`.
func csDecodeValue(_ q: Int16, unit: UInt8) -> Float {
    csUnitIsFixedPoint(unit) ? Float(q) / 256.0 : Float(q)
}

/// Encode a step operand.  Continuous units carry the step as 8.8 (dB / octaves
/// / percent); the enum/plain unit carries a plain position count.
func csEncodeStep(_ v: Float, unit: UInt8) -> Int16 {
    csClampInt16(unit == CS_UNIT_NONE ? v : v * 256.0)
}
/// Inverse of `csEncodeStep`.
func csDecodeStep(_ q: Int16, unit: UInt8) -> Float {
    unit == CS_UNIT_NONE ? Float(q) : Float(q) / 256.0
}

/// Short symbol for a unit, for value/range field labels.
func csUnitSymbol(_ unit: UInt8) -> String {
    switch unit {
    case CS_UNIT_DB:      return "dB"
    case CS_UNIT_HZ:      return "Hz"
    case CS_UNIT_Q:       return "Q"
    case CS_UNIT_PERCENT: return "%"
    case CS_UNIT_MS, CS_UNIT_MS_LOG: return "ms"
    case CS_UNIT_KBPS:    return "kbps"
    default:              return ""
    }
}

// Test signal generator ("siggen") request codes (0xA4-0xA8; 0xA9-0xAE went to
// the subharmonic synthesizer at V30).  See Documentation/Features/test_signals_spec.md.  Transient
// only: never persisted, stopped by preset load / factory reset.  SET_CONFIG
// is an OUT transfer carrying the 36-byte SiggenConfig (never auto-starts;
// restarts with a fade if already running); CONTROL is write-as-read (an IN
// transfer carrying the action in wValue, returning 1 status byte).

let SIGGEN_CFG_VERSION: UInt8 = 1

// SiggenConfig.flags bitmask (spec §5).
let SIGGEN_FLAG_RAW: UInt8    = 0x01   // bypass per-channel crossover + PEQ
let SIGGEN_FLAG_DECORR: UInt8 = 0x02   // independent noise per channel (WHITE/PINK)
let SIGGEN_FLAG_WALK: UInt8   = 0x04   // play masked channels one at a time

// REQ_SIGGEN_CONTROL actions (wValue).
let SIGGEN_CTL_STOP: UInt16     = 0    // fade out, then idle
let SIGGEN_CTL_START: UInt16    = 1    // (re)start with the applied config
let SIGGEN_CTL_STOP_NOW: UInt16 = 2    // immediate hard stop, no fade

// SiggenStatus.state / NOTIFY_EVT_SIGGEN_STATE state byte.
let SIGGEN_STATE_IDLE: UInt8     = 0
let SIGGEN_STATE_FADE_IN: UInt8  = 1
let SIGGEN_STATE_RUN: UInt8      = 2
let SIGGEN_STATE_GAP: UInt8      = 3
let SIGGEN_STATE_FADE_OUT: UInt8 = 4

// SiggenStatus.stopReason / notification reason byte.
let SIGGEN_STOP_NONE: UInt8      = 0
let SIGGEN_STOP_HOST: UInt8      = 1
let SIGGEN_STOP_COMPLETED: UInt8 = 2
let SIGGEN_STOP_PRESET: UInt8    = 3
let SIGGEN_STOP_RECONFIG: UInt8  = 4

// SiggenTypeDesc.timingModel (spec §6): how duration/repeat/gap are read.
let SIGGEN_TIMING_CONTINUOUS: UInt8 = 0
let SIGGEN_TIMING_SWEEP: UInt8      = 1
let SIGGEN_TIMING_PATTERN: UInt8    = 2

// SiggenParamDesc.semantic: what each of p1..p4 means for a type.
let SIGGEN_PARAM_UNUSED: UInt8  = 0
let SIGGEN_PARAM_FREQ_HZ: UInt8 = 1
let SIGGEN_PARAM_MS: UInt8      = 2
let SIGGEN_PARAM_CYCLES: UInt8  = 3
let SIGGEN_PARAM_COUNT: UInt8   = 4
let SIGGEN_PARAM_RATIO: UInt8   = 5
let SIGGEN_PARAM_PATTERN: UInt8 = 6

// SiggenType ids (spec §2).  The catalogue is device-served via GET_CAPS;
// these ids are only used for type-specific UI (labels, glyphs, presets).
let SIGGEN_SINE: UInt8       = 0
let SIGGEN_SQUARE: UInt8     = 1
let SIGGEN_WHITE: UInt8      = 2
let SIGGEN_PINK: UInt8       = 3
let SIGGEN_SWEEP_LOG: UInt8  = 4
let SIGGEN_SWEEP_LIN: UInt8  = 5
let SIGGEN_SWEEP_STEP: UInt8 = 6
let SIGGEN_IMPULSE: UInt8    = 7
let SIGGEN_CLICKS_ALT: UInt8 = 8
let SIGGEN_POLARITY: UInt8   = 9
let SIGGEN_TONE_BURST: UInt8 = 10
let SIGGEN_TONE_PAIR: UInt8  = 11
let SIGGEN_MULTITONE: UInt8  = 12
let SIGGEN_ISP: UInt8        = 13
let SIGGEN_CHANNEL_ID: UInt8 = 14

let SIGGEN_LEVEL_MIN_DB: Float = -120.0
let SIGGEN_LEVEL_MAX_DB: Float = 0.0

// Firmware update request codes

// Preset status codes
let PRESET_OK: UInt8                    = 0x00
let PRESET_ERR_INVALID_SLOT: UInt8      = 0x01
let PRESET_ERR_SLOT_EMPTY: UInt8        = 0x02  // reserved
let PRESET_ERR_CRC: UInt8               = 0x03
let PRESET_ERR_FLASH_WRITE: UInt8       = 0x04
/// App-side only, never on the wire: another DSPi Link session holds the
/// device lock, so the save was not sent.
let PRESET_STATUS_LOCKED: UInt8         = 0xFE

/// Text for a failed preset operation's alert: the lock gets the shared
/// wording, anything else its status code.
func presetFailureText(_ status: UInt8) -> String {
    switch status {
    case PRESET_STATUS_LOCKED: return DeviceLock.refusalMessage
    default:                   return "error \(status)"
    }
}

// Flash result codes
let FLASH_OK: UInt8           = 0
let FLASH_ERR_WRITE: UInt8    = 1
let FLASH_ERR_NO_DATA: UInt8  = 2
let FLASH_ERR_CRC: UInt8      = 3
