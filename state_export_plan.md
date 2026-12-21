# Configuration Export/Import - Parity Plan

Goal: bring the macOS console to parity with the Windows console
(`WeebLabs/DSPi-Console-Windows`) on saving and restoring configuration to
files, and make the two apps' files interchangeable.

---

## 0. Findings (baseline)

Investigated `DSPiConsole/Services/FilterFileService.cs`,
`DSPiConsole/Services/PresetFileService.cs`, `DSPiConsole/Models/PresetDocument.cs`
and `MainWindow.xaml.cs` (lines 5390-5620) against this repo.

**The plain filter file is already at parity here - and ahead in places.**
Commits `e53dd58`, `86f382b`, `c2f36f7`, `2c3bc9c` on `release/v1.1.5` closed
that gap: `FilterFile.swift` round-trips gain (3 dp vs Windows' 1 dp), Q (3 dp
vs 2), every PEQ type including the first-order shapes and the Linkwitz
Transform, per-band bypass, crossover bands, per-input preamp (Windows carries
none), and every input channel. Import maps to channels by **index**
(`[Input 0: ...]` / `[Output 3: ... (Enabled)]`), which is strictly more robust
than Windows' name-keyed headers - a renamed channel still lands correctly.
Nothing needs fixing here for correctness.

**The two apps cannot read each other's filter files.** Same nominal format,
different dialect:

| | macOS | Windows |
|---|---|---|
| Channel header | `[Input 0: USB L]` | `[Master L]` |
| Crossover line | `Xover  1: ON  LR4LP  Fc 2000.0 Hz` | `Crossover  1: ON  LR  LP  Fc 2000.0 Hz  Slope 24 dB/oct` |
| Bypass tag | `[Bypassed]` | `BYP` |
| Notch code | `NT` (reads `NO` too) | `NO` |
| Decimals | `.` only | `.` or `,` (locale-tolerant) |
| Version stamp | `# Format: 2` | none |

A Windows file imported here today silently drops its crossover bands and
bypass flags, and lands **no** channels at all unless a channel happens to be
named `USB L`/`Out L`/`Sub`.

**The whole-device state file does not exist here at all.** This is the real
gap. Windows has `.dspipreset`: a JSON document covering everything a firmware
preset slot covers, with an opt-in import (audio always; volumes and hardware
I/O by checkbox), a progress dialog, and a report of what was skipped.

Two things this repo has that the Windows document **misses**, and which the
macOS version should carry: the per-output matrix delay
(`REQ_SET_OUTPUT_DELAY`, `vm.outputDelayMS`) and the fourth S/PDIF input.

Head start on this side: `captureSnapshot()` in `DSPViewModel.swift:2073`
already reads nearly the whole state set for dirty-tracking. The document
capture is the same read list with the firmware-capability gating already
worked out.

---

## Phase 1 - Document model

New file `DSPi Console/PresetDocument.swift`.

`Codable` structs mirroring the Windows schema exactly (property names are
already camelCase, so the default `JSONEncoder` key strategy matches):
`meta`, `global`, `loudness`, `crossfeed`, `leveller`, `psybass?`, `upmix?`,
`channels[]`, `matrix[]`, `io`. `schemaVersion = 1`; reading a document with a
higher version fails with a user-facing message, same rule as Windows.

**Channel identity.** Windows ids and this app's V16 unified channel numbers are
different schemes, so each channel block carries both. Windows-compatible
`channelId` is written for interop; `eqChannel` + `inputIndex`/`outputIndex` are
additive fields this app prefers on read and `System.Text.Json` ignores.

| | macOS eq channel | Windows `channelId` |
|---|---|---|
| Inputs 1-2 | 0, 1 | 0, 1 |
| Inputs 3-8 | 2..7 | 11..16 |
| Outputs (RP2350) | 8..15, 16 (PDM) | 2..9, 10 |
| Outputs (RP2040) | 2..5, 6 (PDM) | 2..5, 6 |

Additive optional fields (Windows ignores unknown keys, so files stay readable
there): `outputDelayMs` per output channel, `spdifRxPin4` + bit 2 of
`spdifEnabledExt`, `masterVolumeMode`/`outputConfigMode` in meta for
provenance. `spdifRxPins` stays a 3-element array so the Windows reader's loop
bounds are unchanged.

Filter bands are stored as raw wire values (`type` as the firmware enum, LT's
field reuse intact), never as Swift enum names.

**Deliverable:** the model compiles; no behaviour change yet.

---

## Phase 2 - Capture

`PresetDocument.capture(from: DSPViewModel, name: String?)`.

Reads the view model, not the device - the VM is the live mirror, so no bus
quiescing is needed. Optional blocks (`psybass`, `upmix`, `dacHwMute`, the I2S
and ADAT input fields) are written only when the corresponding `*Supported`
flag is true, so a document never claims a feature the source device lacked.
Meta gets platform, wire format version, channel counts, app version, and the
firmware version from `REQ_GET_DEVICE_INFO` fetched off the main thread.

**Deliverable:** capture covered by round-trip unit tests (Phase 6).

---

## Phase 3 - Apply

New file `DSPi Console/PresetDocumentApply.swift`.

`PresetApplyOptions` (audioProcessing always on, volumeLevels and hardwareIO
opt-in) and `PresetApplyReport` (counts applied, channels the device doesn't
have, and a skipped-reason list).

Ordering rules carried over from the Windows implementation, each for a reason:

1. **Input pair links first.** A linked pair mirrors preamp and PEQ writes to
   its partner; applying links afterwards lets the device's *current* link
   state rewrite what was just pushed.
2. **Outputs: disable pass, then enable pass.** An enable can conflict with an
   output the document is about to switch off (PDM vs S/PDIF 3 on RP2040).
3. **Slot types before pins.** A slot switching to I2S changes what its pin
   assignment means and regenerates auto channel names.
4. **S/PDIF pins before enables**, so an input being switched on already points
   at the right GPIO.
5. **PDM pin moves need a disable/enable cycle** when the firmware answers
   `PIN_CONFIG_OUTPUT_ACTIVE`.

Bands the connected firmware can't represent are neutralised and reported, not
written blind - reuse the existing `isUnsupported(_:vm:)` ladder from
`FileMenuActions`, extended to clear per-band bypass on firmware without it.

Threading: the whole apply runs on a background queue. The EQ/gain/delay
setters are async fire-and-forget onto the USB serial queue, but every pin and
clock setter is a blocking control transfer, so this cannot run on the main
thread. Progress is reported back to main.

After a successful apply the preset dirty-state snapshot is refreshed so the
window reflects "live but unsaved" honestly.

**Deliverable:** apply path exercised against hardware (Phase 6).

---

## Phase 4 - UI

`FileMenuActions` in `DSPi_ConsoleApp.swift`, in the existing
`CommandGroup(after: .newItem)` block below the filter items:

- **Export Device Configuration...** - `NSSavePanel`, default name
  `DSPi Configuration.dspipreset`, success alert summarising channels, active
  bands, crossover bands and crosspoints.
- **Import Device Configuration...** - `NSOpenPanel` accepting `.dspipreset`
  and `.json`, then an options sheet in the app's existing `NSAlert` +
  accessory-view style: provenance line (platform, firmware, saved date), a
  platform-mismatch note when the source and target differ, and the two opt-in
  checkboxes. Then a progress sheet, then a result alert listing anything
  skipped and the reminder that the changes are live but not yet stored in a
  preset slot.

A `.dspipreset` UTType is exported in the Info.plist so the panels and Finder
know the extension.

**Deliverable:** both menu items work end to end against a device.

---

## Phase 5 - Filter file cross-dialect reading

Extend `FilterFile.swift` and `parseDSPiFile` to read what Windows writes,
without changing what this app writes (so existing files and tests are
unaffected):

- Accept `Crossover` as a third `Bank` keyword alongside `Filter`/`Xover`, and
  parse its family + `HP`/`LP` + `Slope NN dB/oct` form back to a `FilterType`
  via `CrossoverFamily` composition.
- Accept a bare ` BYP` bypass tag as well as `[Bypassed]`.
- Accept comma decimal separators and thousands grouping in `number(_:)`.
- Accept Windows' name-keyed headers (`[Master L]`, `[SPDIF 1 L]` ... `[PDM]`)
  as a fallback when the index-keyed pattern doesn't match, mapping through the
  same Windows-id table from Phase 1.

**Deliverable:** a Windows-exported filter file imports here with its
crossovers and bypass flags intact.

---

## Phase 6 - Tests

Pure-logic (`DSPi ConsoleTests`, no device; the folder is a synchronized group
so new files need no project edit):

- `PresetDocumentTests` - encode/decode round-trip; schema-version rejection;
  channel-id mapping both directions on both platforms; LT field reuse survives;
  unknown keys tolerated; a checked-in Windows-written fixture decodes; a
  macOS-written document contains every key the Windows reader requires.
- `FilterFileTests` additions - the Windows dialect lines from Phase 5.

Live device (`HardwareIntegrationTests`, self-skips with nothing attached):

- Capture, mutate several fields across every block, apply, re-read each value
  through an independent decode path, then restore the original document.
- Verify the report names a skipped block when a feature is unsupported.

**Deliverable:** `xcodebuild test` green under Xcode 26.2.

---

## Outcome

All seven phases are implemented and the full suite (194 tests, 8 pre-existing
skips) passes under Xcode 26.2 against a connected RP2350 on wire format V28.

New files: `DSPi Console/PresetDocument.swift` (model, channel-id table, file
I/O), `DSPi Console/PresetDocumentTransfer.swift` (capture and apply),
`DSPi ConsoleTests/PresetDocumentTests.swift` (13 pure-logic tests),
`DSPi ConsoleTests/PresetDocumentHardwareTests.swift` (3 live-device tests).

Changed: `FilterFile.swift` (Windows dialect), `DSPi_ConsoleApp.swift` (menu
items, panels, options sheet, progress sheet, result report, and the Windows
header fallback in `parseDSPiFile`), `DSPViewModel.swift` (two helpers hoisted
out of view code: `firmwareSupports(filterType:)` and
`outputEnableWouldConflict(_:)`), `MatrixMixerView.swift` (uses the hoisted
conflict check).

**Bug found by the live-device test.** A linked input pair mirrors a preamp
write onto its partner, so applying a document channel by channel wrote input
1's value straight back over input 0's. The apply now writes the lower half of
a linked pair only and lets the mirror give the pair its single value.

Two guards added beyond the original plan: the export refuses to run before the
device has reported its platform (channel ids depend on it), and the S/PDIF pin
array is pinned at three entries by a test, with the fourth input's pin in its
own field, so a reader that indexes the array by its own fixed length can't
walk off the end.

## Phase 7 - Audit (results)

**1. Build and tests.** 194 tests, 0 failures, under Xcode 26.2. The live-device
run (8 skips, the pre-existing ones) was against a connected RP2350 on wire
format V28; later runs show 25 skips because the device was unplugged, and the
three configuration hardware tests self-skip.

**2. Conventions.** No em-dashes anywhere in the new or changed files. One
comment corrected (the read-keyword list was described as ordered longest-first,
which it isn't and doesn't need to be). Two helpers were hoisted out of view
code into `DSPViewModel` rather than copied: `firmwareSupports(filterType:)` and
`outputEnableWouldConflict(_:)`; both replacements are logically identical to
what they replaced.

**3. No regression in the filter path.** The diff touches only the parser side
of `FilterFile.swift` - `format`, `formatPreamp`, `formatVersion` and the `Bank`
raw values are untouched, and the only deletion in `DSPi_ConsoleApp.swift` is
the body of `isUnsupported`. Export output is therefore byte-identical, and the
existing round-trip tests still pass.

**4. Cross-check against the C# model.** Every property of every class in
`PresetDocument.cs` is present in a real captured document, with compatible
types; each array matches the length the C# side declares (`inputPreampsDb` 8,
`inputPairLinked` 4, `outputPins` 5, `outputSlotTypes` 4, `spdifRxPins` 3,
`i2sRxPins` 4); the byte-typed fields are in range; and `savedUtc` is plain
ISO-8601 with a `Z`, which `DateTimeOffset` parses. The only extra keys are the
five additive ones: `meta.masterVolumeMode`, `meta.outputConfigMode`,
`channels[].eqChannel` / `inputIndex` / `outputIndex`, `channels[].outputDelayMs`
and `io.spdifRxPin4`. `System.Text.Json` ignores unknown members by default
(`PresetFileService.ReadOptions` sets only the naming policy and case
insensitivity), so they cost the Windows reader nothing.

**5. Coverage against this app's own notion of preset state.** All 76 fields of
`PresetSnapshot` - what the app compares to decide a preset is dirty - are in the
document. The document is a superset: it also carries listening volume, the PEQ
pair links, the I2S clock-pin mode and slave BCK pin, and the DAC hardware mute.

**Deliberately not in the document:** control-surface bindings, the UART/I2C
control interfaces, test-signal generator state, Core 1 mode, and the device's
preset slot names and active slot. None are in the Windows document either; the
first two are board-level configuration rather than a listening setup, the third
is a runtime tool, and the last belongs to the device's own preset directory.
The master-volume and output-config *modes* are carried in `meta` for
provenance only and are never applied - they decide how the device treats its
own storage, which is not the file's business.

**Known asymmetry.** Files move Windows -> macOS for both formats, and
macOS -> Windows for `.dspipreset`. A filter `.txt` written here still won't
open there: the Windows parser looks for `Filter`/`Crossover`, `BYP` and `NO`,
and doesn't know this app's `Xover`, `[Bypassed]` or `NT`. Closing that needs a
change on the Windows side.
