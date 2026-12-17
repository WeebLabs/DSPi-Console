# Wi-Fi devices: UX shape

*Status: shape only, no UI code. Written 2026-12-06 with the impeccable `shape` playbook, mode Operate. No owner interview took place: every decision below is an assumption marked for review. PRODUCT.md was captured from README.md and the app for this pass and also needs review.*

Dark mode only. Nothing here introduces a new visual world. It extends the incumbent Settings window and status row with their own components and wording.

## Models in the existing app

| What | Modelled on |
|---|---|
| Page structure: grouped `Form`, `Section` with a `Label` header, footnote in `.caption2` secondary | `ControlInterfacesSettingsTab` (`DSPi_ConsoleApp.swift`), `NetworkingSettingsView.swift` |
| Row: icon, title, one-line detail, trailing control | `settingRow` / `settingLabel` in `ControlInterfacesSettingsTab` |
| Live state pill (Active / Inactive / Disabled) beside an enable switch | `interfaceHeader` in `ControlInterfacesSettingsTab` |
| Apply / Revert row with an inline status message | `applyRow` in `ControlInterfacesSettingsTab` |
| Inline error line `Label(text, systemImage: "exclamationmark.triangle.fill")` | `NetworkingSettingsView.headerSection` |
| "Configured over USB only" explanation as a closing caption | `ControlInterfacesSettingsTab` closing section |
| Page appears only when the device supports it | `SettingsCategory.isAvailable` in `SettingsView` |
| Bluetooth input section: enable switch with icon and caption, live state row with a dot, header `Label`, footer caption | S/PDIF, I2S and ADAT input sections of `HardwareSettingsTab(section: .spdif)` (Settings > Inputs) |
| Connection dot, device picker, short orange notices | `ConnectionStatusIndicator` (`Components.swift`) |
| Route submenu "via USB (Direct)" and the "Reached ..." tooltip | `DevicePickerButton` and `DSPiDevice.routeLabel` (`USBDevice.swift`) |

## 1. Job and audience

A DSPi owner with a Pico W or Pico 2 W build wants to put the board somewhere without a USB cable (beside an amplifier, in a rack) and keep tuning it from this Mac. Setup happens once, at the desk, with the board on USB. Daily use is over Wi-Fi, and the cable comes back only for firmware installs, pin changes and recovery. Success: the board shows up in the device picker over Wi-Fi with no typing, stays the same device when the cable comes and goes, and the user always knows which link is in use and what it cannot do.

## 2. Screens

### 2.1 Settings > Wireless (new page)

- Sidebar group **System**, after **Control Interfaces** would fit too, but the radio is closer to transport than to hardware. Assumption: put it in **Control**, after Control Interfaces, titled **Wireless**, SF Symbol `wifi`. Open question for the owner.
- Shown only when the connected build has the RADIO page (`SYS.PAGE_LIST` contains 0x0D). Hidden for every other board, as Control Interfaces is hidden today.
- Editable only over USB. Over Wi-Fi every control is read-only and a banner says why (state W).
- Bluetooth audio is an input, so its settings live on Settings > Inputs (section 2.3), not here. The reset below still covers Bluetooth. The sidebar title stays **Wireless**: the page holds the Wi-Fi settings and a reset that clears the whole radio, Bluetooth included. *Updated 2026-12-06.*

```
+------------------------------------------------------------------+
| [wifi] Wi-Fi Network                                              |
|  [wifi]     Network          ExampleNet               [Change...] |
|             Connected, signal good (-58 dBm), channel 6           |
|  [network]  Address          192.0.2.40                           |
|  [flag]     Country          Germany (DE)                         |
|             Built into the firmware. Sets the channels the radio  |
|             may use.                                              |
|  [power]    Join this network                          [ (o)  ]   |
|                                                                   |
| [antenna] Wi-Fi Control                     ( Active )   [ (o) ]  |
|             Lets this Mac control the device over Wi-Fi.          |
|  [person.2] Allow Any Console on This Network          [ (o) ]    |
|             No access token is needed, so anything on this        |
|             network can control this DSPi.                        |
|  [key]      Access token     Set on this Mac        [Regenerate]  |
|  [number]   Port             43715 (default)                      |
|                                                                   |
|  [reset]    Reset Wireless Settings                    [Reset...] |
|             Removes the network, turns off Wi-Fi control and the  |
|             Bluetooth input, and forgets every Bluetooth pairing. |
|                                                                   |
| Wireless settings change only over USB. Over Wi-Fi this page is   |
| read-only, so a setting can never cut off the link it travels on. |
+------------------------------------------------------------------+
```

**Change... (network sheet).** A sheet, not a new page, because it is a short focused task with a secret in it:

```
+----------------------------------------------+
| Join a Wi-Fi Network                          |
|  Network name   [ExampleNet           ]       |
|  Password       [••••••••             ] [eye] |
|  Security       [Automatic        v]          |
|                                               |
|  ( progress line: Sending network... )        |
|                              [Cancel] [Join]  |
+----------------------------------------------+
```

- Network name is typed. A Scan button (RADIO.WIFI_SCAN) is a later addition. Open question.
- The password field is a `SecureField`. It is cleared when the sheet closes, whatever the outcome, and never prefilled. Console does not store it.
- Join stays disabled until the name is 1 to 32 bytes and the password is empty (open network) or 8 to 63 characters or 64 hex digits.
- No country field. *Updated 2026-12-17: the Wi-Fi country is one code fixed in the firmware, and `RADIO.WIFI_COUNTRY` is read only. Console never writes it, on any firmware.*

### 2.2 Device picker and status row (existing, extended)

```
 (*) Living Room DSPi  [wifi]  ^v      Wired-only setting skipped over Wi-Fi
  ^dot  ^picker face    ^link glyph       ^existing orange notice slot
```

- The picker face keeps the board's name. A small link glyph sits after it: none for USB (today's look stays), `wifi` for Wi-Fi. Its tooltip uses the existing "Reached ..." wording: "Reached over Wi-Fi (192.0.2.40)".
- A board known on both links is one row with the existing route submenu: "via USB (Direct)" and "via Wi-Fi". USB is the default route. Picking "via Wi-Fi" while the cable is in is allowed and sticks until the user picks USB again. Open question: the core today always prefers USB; a sticky Wi-Fi choice needs a small core change.
- The connection dot keeps green and red and adds amber for degraded.

### 2.3 Settings > Inputs: Bluetooth Input

*Added 2026-12-06.* One more input section on the Inputs page, after ADAT Input and before Source Names, laid out as the other inputs: an enable switch with the `power` icon and a caption, then the rows that only matter while it is on.

```
+------------------------------------------------------------------+
| [radiowaves] Bluetooth Input                                      |
|  [cable]    Connect over USB to change these settings. (not USB)  |
|  [power]    Enable Bluetooth Input                     [ (o) ]    |
|             Lets Bluetooth devices play audio to this DSPi.       |
|             Turn it on, then choose Bluetooth as the input source.|
|  [waves]    Status                                    * Active    |
|  [eye]      Discoverable                               [ (o) ]    |
|  [link]     Connectable                                [ (o) ]    |
|  [iphone]   Paired Devices                                        |
|             2 devices paired    [Forget Bluetooth Pairings...]    |
|                                              Revert  [Apply]      |
|  Devices pair with this DSPi as a Bluetooth speaker. These        |
|  settings change only over USB.                                   |
+------------------------------------------------------------------+
```

- Shown only on radio builds: the connected build implements `RADIO.WL_SOURCES`, or, on firmware from before it, `RADIO.BT_AUDIO_STATUS` (then the section is the update note in 2.4). The Inputs page itself is listed when the device answers the input source probe or the section is shown, so a radio build never loses its Bluetooth settings to a hidden page. *Updated 2026-12-16: `RADIO.BT_CONFIG` is retired.*
- Writes go over local USB only. Over Wi-Fi or through a hub the section keeps showing the device's values, every control is disabled with the tooltip "Available over USB only.", and the section opens with the caption "Connect over USB to change these settings."
- The live state, shown as a pill on the old Wireless page, is a Status row with a coloured dot, as the I2S and ADAT lock rows show theirs.
- The section and the Wireless page share one `WiFiAdoption` and one `WirelessSwitches` (`AppState`). The switches re-read the Bluetooth state when a pairing or wireless reset ends, whichever page started it.
- The Forget Bluetooth Pairings confirmation is a modal `NSAlert`, as the I2S clock mode switch on the same page uses.
- *Updated 2026-12-06.* Bluetooth is input source 7. It is listed wherever the other sources are (sidebar Source picker, Source Names, the Statistics window's active source, preset apply) on radio builds, and the picker offers it only while the sink switch is on, as it offers a wired source only while its input block is on. Bluetooth is stereo, so the input strips follow the two-channel layout.
- Copy calls the unit "this DSPi" wherever it meets the Bluetooth devices that pair with it, so "device" always means the phone, tablet or computer.
- Unapplied edits live in the shared `WirelessSwitches`, not the view. A refresh never drops them; a confirmed pairing or wireless reset that the device carried out, a device switch or a reconnect does, and so does a refresh that finds the device already holds them.

### 2.4 Wireless sources (`RADIO.WL_SOURCES`)

*Added 2026-12-16.* Firmware 1.1.7 (81a5825) replaced `RADIO.BT_CONFIG` and `RADIO.AIRPLAY_CONFIG` with one list of wireless audio sources, row 0 Bluetooth, row 1 AirPlay, row 2 VBAN (firmware `wireless_sources_spec.md`). Console reads it into `WirelessSources` (`WiFi/WirelessSources.swift`) and writes one row per SET.

- **Two sections.** *Updated 2026-12-17.* Row 0 is the Bluetooth Input section (2.3). Every other row belongs to the Wi-Fi Inputs section (2.7), which replaced the AirPlay Input section.
- **Auto Switch** on Bluetooth shows only when the row reports the capability. Copy: "Reachable while another input is selected. A device that starts playing takes the input, and the previous input comes back when it disconnects."
- **Live state** comes from the row's live bits, beside the Bluetooth playout already read from `RADIO.BT_AUDIO_STATUS`. Status detail "Switched here automatically" when the auto switch moved the input (return armed), "Reachable while another input is selected" when Bluetooth is reachable from another input.
- **Read length.** *Added 2026-12-17.* Console asks for 36 bytes (room for eight rows). The device answers only the rows it has and the parser takes the count from the header, so a firmware that adds a row needs no app change.
- **Pending write (Bluetooth).** The controls show the row's "in effect" byte. While the row's own write-queued bit is set, the line left of Revert reads "Saving to the device..." with a small spinner, and the model re-reads every 0.25 s (up to 6 s) until the device has stored it. Another radio setting queued (header flag 1) does not show here.
- **Refusals.** `VC_ERR_STATE` on turning a source off: "Bluetooth is the input source. Choose another source before turning this input off." and, for any Wi-Fi row, "<Name> is the input source. Choose another source before turning <Name> off." `VC_ERR_UNSUPPORTED`: "This firmware does not include <Name>." `VC_ERR_VALUE`: "This firmware does not accept that <Name> setting." Anything else uses the generic refusal text. Bluetooth shows them left of Revert and Apply; the Wi-Fi Inputs section shows them in orange under the row that was refused. *Updated 2026-12-17.*
- **Firmware before the list** (1.1.7 beta 1 to 3, `BT_CONFIG` and no `WL_SOURCES`). Console and firmware ship as a matched pair and Console offers the update, so there is no `BT_CONFIG` path: the generated command table no longer has it. The Bluetooth Input section is one row, "Firmware Update Needed" / "Update the firmware to change Bluetooth input settings.", and Bluetooth is not offered in the Source picker.
- **Backups.** *Updated 2026-12-17 (VBAN).* The VBAN row's enable and auto switch travel in `sources` like AirPlay's. Where the VBAN row is built, the block also carries `vbanStreamName` (`RADIO.VBAN_NAME`, the name in effect, empty for none). A restore writes the name before the rows, so an auto switch the rows turn on already has its stream, and skips it with "VBAN stream name (not in this firmware)" where the row is not built. Files without the key load as before and leave the name alone. The `wireless` block carries `sources` (each built row's settings in effect) and still writes `bluetoothConfig` (the Bluetooth row byte) so older Console builds can restore it. A file with only `bluetoothConfig`, from an earlier Console, restores as the Bluetooth row. Bits a row does not take are dropped with a note, and a row the device does not build is skipped with a note when the file had it on. The restore step is titled "Wireless inputs".

### 2.5 AirPlay as input source 8

*Added 2026-12-16 (owner approved). Updated 2026-12-16.* AirPlay is `INPUT_SOURCE_AIRPLAY` 8 on RP2350 images built with AirPlay. Firmware with `INPUT.SOURCES` says directly whether AirPlay exists and is selectable (section 2.6). On firmware without it, Console reads `RADIO.WL_SOURCES` (`fetchWirelessInputConfig()`), offers AirPlay only when the AirPlay row reports "built" and "an input on this platform" (RP2040 AirPlay images report built without the input bit, as `airplay_selectable()` is false there), and treats the row's enable bit as the source's block, as it does for Bluetooth.

- **Picker.** AirPlay follows Bluetooth in the Source picker, titled "AirPlay", offered only while enabled. Off, it is hidden like Bluetooth with its sink off, and still shown while it is the live source.
- **Refusal.** Picking it after another Console turned it off: "AirPlay input is off. Turn it on in Settings > Inputs.", then the switch is re-read.
- **Auto switch and return** arrive as the `input_config.input_source` PARAM_CHANGED notification, which moves the picker, as for Bluetooth. The Inputs page re-reads the source list when the input moves to or from AirPlay.
- **Settings** live in the Wi-Fi Inputs section (2.7). *Updated 2026-12-17.* The switch is held on while AirPlay is the input. When the AirPlay row's enable bit changes, Console also re-reads `INPUT.SOURCES` so the picker follows without waiting for the event.
- **No name.** The firmware's name table has 8 slots (0 to 7) and no entry for AirPlay, so AirPlay has no Source Names row, no rename menu, nothing in a backup's source names and never a name read. Its title is always "AirPlay".
- **Stereo.** The input strips use the two-channel layout, as for Bluetooth. Rate and output latency come from the device's own reports; the firmware runs 0.67 and 1 ms as 2 ms while AirPlay (or Bluetooth) is the input and says so per option in `OUTPUT.LATENCY` options, which Console already shows. No extra copy was added, as none exists for Bluetooth.
- **Presets.** A preset naming AirPlay keeps source 8; applying it where AirPlay is off or absent is skipped with the same wording as Bluetooth ("Input source AirPlay (the AirPlay input is off; turn it on in Settings > Inputs)").

### 2.5a VBAN as input source 9

*Added 2026-12-17.* Firmware cfd3650 makes VBAN (16-bit stereo PCM over UDP 6980) `INPUT_SOURCE_VBAN` 9, in the same RP2350 AirPlay images, with `RADIO.WL_SOURCES` row 2 built, `RADIO.VBAN_NAME` 0x4B and `RADIO.VBAN_STATUS` 0x4A (RADIO page revision 4). Console handles it exactly as AirPlay (2.5): `INPUT.SOURCES` bit 9 decides whether it exists and is offered, with the VBAN row (built, an input, enabled) as the fallback. It follows AirPlay in the picker, titled "VBAN", has no name slot, is stereo, and a preset naming it is skipped with "Input source VBAN (the VBAN input is off; turn it on in Settings > Inputs)" where it cannot be selected. Picking it after it was turned off elsewhere shows "VBAN input is off. Turn it on in Settings > Inputs.".

- **Gating.** Every VBAN control keys off the row's capabilities, never a version number. Firmware before cfd3650 reads row 2 as zero, so VBAN stays the dimmed "Not in this firmware" line and `RADIO.VBAN_NAME` is never read. The name is read only when the row is built and `SYS.PAGE_COMMANDS` does not rule the command out.
- **Latency.** VBAN uses AirPlay's stored latency; Console has no separate control (as for AirPlay, 2.7 "Not here").
- **Link policy.** `RADIO.VBAN_NAME` SET is config (radio settings are admin only; the firmware takes it over USB only). `RADIO.VBAN_STATUS` SET only clears counters and is control, like `SYS.STATS_RESET`. Both rows were added to Console's copy of `Link/policy/commands.json`; DSPi-Link's own copy still needs them.

### 2.6 How the Source picker decides what to offer

*Added 2026-12-16.* Firmware with `INPUT.SOURCES` (0x0313, INPUT page revision 3) answers two little-endian u16 masks: bit n of the first is set when source n exists in the build, bit n of the second when a SET of `INPUT.SOURCE` to n would be accepted now. Console holds them in `deviceInputSourceMasks` and derives everything from `inputSourceMasks`.

- **Picker.** The sources in the selectable mask, in menu order (USB, S/PDIF 1 to 4, I2S, ADAT, Bluetooth, AirPlay), plus the live source even when it is no longer selectable. Source Names lists the valid mask.
- **Valid means the board can ever offer it.** ADAT is clear on RP2040, and Bluetooth and AirPlay are clear when no radio is fitted, so such a board has no Source Names row for them. Before this, a radio image with no radio fitted still listed Bluetooth, because its `RADIO.WL_SOURCES` row reports built and input either way. Console trusts the mask as it arrives, keeping selectable within valid. A preset naming a source outside the valid mask is skipped as "this device has no ... input".
- **Older firmware.** When the command is absent from `SYS.PAGE_COMMANDS`, or the read fails or is short, `fallbackInputSourceMasks` builds the same two masks from the individual settings (S/PDIF block switch and count, I2S enable, ADAT enable and pin, the Bluetooth and AirPlay rows of `RADIO.WL_SOURCES`). The picker reads the masks either way, so there is one code path.
- **Updates.** *Updated 2026-12-16.* The firmware pushes `NOTIFY_EVT_INPUT_SOURCES` (0x16, 8 bytes, bytes 4 to 7 the GET reply) within about 50 ms of any change from any cause, coalesced, latest wins, never at boot. Console applies it directly over USB, a Link hub and Wi-Fi alike. The masks are also read on connect and on every full resync (BULK_INVALIDATED, a Link RESYNC, a refused write), which covers a missed event. A read already in flight when an event arrives drops its answer, so it cannot put older masks back. Older firmware never sends the event and the fallback rebuilds the masks from settings that already update live.
- **Refusal copy** ("AirPlay input is off. Turn it on in Settings > Inputs.") still comes from the per-source reason, which the masks do not carry. The Bluetooth and Wi-Fi Inputs settings sections stay driven by `RADIO.WL_SOURCES`.

### 2.7 Wi-Fi Inputs section

*Added 2026-12-17.* One section on the Inputs page, after Bluetooth Input, for every Wi-Fi audio protocol: the Bluetooth section's equal for the network side. Model in `WiFi/WiFiInputs.swift` (pure, unit tested), view in `WiFi/WiFiInputsSection.swift`.

- **Rows.** Console keeps a catalogue of the Wi-Fi protocols it can name, in display order: AirPlay (row 1), VBAN (row 2), Opus over RTP (row 3, the next row the firmware will add). Each entry is matched to the device's row of the same index. A row index the device reports and the catalogue lacks is still listed, as "Wireless source <n>", so the list stays device driven.
- **Available rows** (built and an input on this platform) show the icon, name, a one-line description, the live status (dot and word, as the Bluetooth Status row) and a switch. Descriptions: AirPlay "Play from a Mac, iPhone or iPad on this network.", VBAN "Play from Voicemeeter and other VBAN senders.", Opus over RTP "Play Opus streams sent over RTP from a computer."
- **Unavailable rows** (no row, or a row not built) collapse to one quiet line below the working rows: a dimmed tile, the name, and "Not in this firmware" (built but not an input here: "Not available on this device") at the trailing edge. No switch and no description; the description is the tooltip. VoiceOver reads "<Name>, Unavailable, not in this firmware". They stay listed so the section reads as the list of supported protocols. *Updated 2026-12-17 (redesign).*
- **Layout.** *Redesigned 2026-12-17.* A list, one row per protocol: a 28 pt rounded tile with the protocol glyph (accent-tinted while on), the name with the status as a small capsule (dot and word) beside it, the description below at full width, and the switch at the trailing edge, so every switch lines up whatever the status word. A new protocol is one catalogue entry and needs no view change.
- **Section shown** only while at least one protocol is available. Images without AirPlay (every RP2040 image, RP2350 images built without it) show no Wi-Fi Inputs section at all, so they never see a list of protocols that cannot work.
- **Status words.** Switching (yellow, "A stream is waiting for the input"), Playing (green) or Waiting (yellow, "No audio yet") while it is the input, the reachable word (AirPlay "Advertised", others "Listening", green) when reachable from another input, Inactive (orange, "Not reachable on the network now") when auto switch is on yet it is not reachable, Standby (grey, "<word> only while it is the input") when auto switch is off. Off shows no status.
- **In-use lock.** While a protocol is the input (live bit 1) or the Source picker has it selected (which covers the pending input), its switch is disabled and a lock line reads "In use as the input" (", switched here automatically" when a return is armed). The tooltip carries the refusal text. A `VC_ERR_STATE` that still arrives (another Console changed the input) shows under the row and the switch returns to the device's value.
- **Auto Switch** is one switch in its own group below the protocol list (it governs the list, so it is not drawn as one of its rows), with the same tile column, a line naming the protocols it applies to ("Applies to AirPlay and VBAN."), and the footer under it. It is shown when any available row has the capability. It writes bit 8 to every such row, including rows that are off: the firmware stores AirPlay's auto switch separately from its enable and takes it on an off row (`radio_wl_sources_set`), so a protocol turned on later already agrees. When the rows disagree (another client set them), the switch shows off with "On for AirPlay, off for VBAN. Changing it sets them all." in place of the scope line and the next change writes only the rows that differ. Caption: "When on, a sender that starts playing takes the input until it stops. When off, a protocol is reachable only while it is the input."
- **Writes are immediate,** one row SET each, sent in display order on the radio queue (`WirelessSwitches.writeWiFiInputs`). There is no Apply: each switch is one setting with no interplay, unlike Bluetooth's three related bits. The new value shows at once and is held in `WiFiInputsPending` until a read queued after the write reports it, so a read already in flight cannot flip a switch back. A refusal drops only its own row's value. While a write is in flight or any row reports its write queued, the section header shows a small spinner (the Wireless page's loading pattern), and the list is re-read every 0.25 s until the device has stored it.
- **Off USB.** `WL_SOURCES` SET is USB only. Over Wi-Fi, Bluetooth control or a Link hub, the section shows the wired-only caption at the top, every switch is disabled with the "Available over USB only." tooltip, and no write is sent.
- **VBAN stream name.** *Added 2026-12-17. Updated 2026-12-17 (saved through the Settings save bar).* While VBAN is on, its row carries a "Stream name" field below the description, on the same left edge, as Bluetooth's scan options show only while its sink is on. It is the same `DraftNameField` as Device Name and Source Names (the orange not-saved dot, the clear button inside) and the same save flow: typing only edits `SettingsSaveCoordinator.vbanNameEdit`, the shared "Unsaved changes" bar appears, and its Save (Return is its shortcut) writes `RADIO.VBAN_NAME`, while Revert drops the edit. Nothing is written on focus loss or when the page closes; an unsaved edit stays as a draft until Save or Revert, as every other Settings draft does, and is discarded when another device is selected. Chosen over the Bluetooth section's Apply and Revert row because the closest existing case is a text setting stored in the device's flash over USB, which is the board name. The field takes printable ASCII, at most 16 characters (filtered as typed); an empty field stores no name (one NUL). After a save the name shows at once and is held until a read reports it; the section spinner and 0.25 s re-reads cover a queued name write as they cover rows, and a refusal keeps the draft and shows under the field. Under it: "Auto Switch takes the input only for a stream with this name. Once VBAN is the input, any stream plays." When VBAN's auto switch is on and no name is stored, that line becomes an orange warning: "Auto Switch is on, but with no stream name it never switches to VBAN." Off USB the field is disabled like the switches.
- **Not here.** AirPlay stream health stays in the Statistics window (Stats for Nerds); the AirPlay latency setting (`RADIO.AIRPLAY_STREAM` SET) has no control in Console.

## 3. States and copy

### Wireless page

| State | What shows | Copy |
|---|---|---|
| Loading | Rows with their last values dimmed, a small spinner in the section header | none |
| Radio absent (build has RADIO but radio failed) | Section replaced by one row | "The radio did not start. Restart the device; if this persists, reinstall the firmware." |
| No network stored | Network row value "Not set", Change... reads **Choose...** | "Not set" |
| Joining | Network row value with a spinner | "Connecting to ExampleNet..." |
| Joined | Signal words from RSSI: good (-60 or better), fair (-61 to -72), weak (below -72) | "Connected, signal good (-58 dBm), channel 6" |
| Joined, no address | Amber text | "Connected, waiting for an address from the router" |
| Country row (shown when `RADIO.WIFI_COUNTRY` answers) | Read only; the code in use named in the Mac's language, XX as "Worldwide (XX)". The stored bytes are ignored. *Added 2026-12-17.* | Caption "Built into the firmware. Sets the channels the radio may use." |
| Country refused (flag 1) | Caption in orange instead | "The radio refused the firmware's country, so it uses worldwide channels only. Networks on some channels may not be found." |
| Wrong password | Red line under the row, sheet reopens on Change... | "The password was not accepted. Check it and try again." |
| Network not found | Red line | "ExampleNet was not found. Check the name and that the network is in range." |
| No address (timeout) | Red line | "Joined ExampleNet but the router gave no address. Check that DHCP is on." |
| Join failed, other reason | Red line | "Could not join ExampleNet." with the reason in the tooltip |
| Wi-Fi off (join switch off) | Network rows dimmed | "Wi-Fi is off. The device will not join any network." |
| Control off | Pill **Disabled**, token and port rows hidden | "Lets this Mac control the device over Wi-Fi." |
| Control on, token set here | Pill **Active**, token row "Set on this Mac" | "Set on this Mac" |
| Control on, token from another Mac | Pill **Active**, token row amber | "Set by another Mac. Regenerate to control it from this Mac; the other Mac then loses access." |
| Token not set | Token row | "Not set" |
| Regenerate confirm | Standard `NSAlert` (the one destructive action here) | Title "Replace the access token?" Body "Any other Mac using the current token loses Wi-Fi access to this device until it is set up again over USB." Buttons **Replace** / **Cancel** |
| Open mode off (shown while control is on and read over USB) | Switch off, caption secondary | Title "Allow Any Console on This Network". Caption "No access token is needed, so anything on this network can control this DSPi." *Added 2026-12-06.* |
| Open mode confirm (turning it on only; off needs none) | `NSAlert`, **Allow** destructive | Title "Allow any Console on this network?" Body "Any Mac or app on this network can then control this DSPi without an access token. Only one can control it at a time, and any of them can take control from another." then "Turn this off to require the access token again." Buttons **Allow** / **Cancel** |
| Open mode on | Switch on, same caption in orange; token row reworded | Token set here: "Set on this Mac. Not needed while any Console is allowed." Otherwise: "Not needed while any Console is allowed". Regenerate stays, since the token matters again once open mode is off. Turning Wi-Fi control off leaves open mode as it is (firmware defaults it on since 2026-12-10). *Changed 2026-12-10.* |
| Control on, Wi-Fi not joined | Pill **Inactive** | "Inactive until the device joins a network." |
| Applying | Apply row spinner, as Control Interfaces | "Saving to the device..." |
| Reset row (WIFI_FORGET scope 1) | Last section before the closing caption, button **Reset...** | "Removes the network, turns off Wi-Fi control and the Bluetooth input, and forgets every Bluetooth pairing." |
| Reset confirm | Alert | Title "Reset wireless settings?" Body names the network, Wi-Fi control, the Bluetooth input and pairings, then that this Mac cannot reach the device over Wi-Fi until control is on again and that each Bluetooth device must forget this DSPi. Buttons **Reset** / **Cancel**. Once the device accepts it, Console drops its token and Wi-Fi record for the device. |
| Reached over Wi-Fi (state W) | Every control disabled, a banner row at the top | "Connect the device over USB to change wireless settings. Changes made over Wi-Fi could cut off the connection they travel on." |

### Inputs page, Bluetooth Input section

*Updated 2026-12-06: moved here from the Wireless page.*

| State | What shows | Copy |
|---|---|---|
| Bluetooth off | Switch off, Status, Discoverable and Connectable rows hidden | "Lets Bluetooth devices play audio to this DSPi. Turn it on, then choose Bluetooth as the input source." |
| Bluetooth on and running | Status row, green dot | **Active** |
| Bluetooth on, other input holds memory | Status row, orange dot, orange line under the title | **Inactive**, "Inactive while the current input source or AirPlay needs its memory. Choosing Bluetooth as the source starts it." |
| Bluetooth is the input source | Status row with the playout from `BT_AUDIO_STATUS` byte 169 and the rate at 228 | **Playing**, green, "Input source, 44.1 kHz"; **Waiting**, yellow, "Input source, no audio yet" |
| Turning it off while it is the source | Switch disabled, orange line under its caption, Apply disabled if the edit was made before the switch | "Bluetooth is the input source. Choose another source before turning this input off." The same text if the device refuses the write (`VC_ERR_STATE`). |
| Bluetooth picked as source while its input is off | Status row notice (the picker only offers it while on, so this follows another console or a reset) | "Bluetooth input is off. Turn it on in Settings > Inputs." on up to two lines, so the recovery step is not truncated |
| Paired Devices row | Shown while Bluetooth is on or any pairing is stored; button **Forget Bluetooth Pairings...**, disabled with none stored | "No devices paired", "1 device paired", "3 devices paired" (", one connected now" while one is) |
| Forget pairings confirm (WIFI_FORGET scope 2) | `NSAlert` | Title "Forget all Bluetooth pairings?" Body "Every paired device is removed from this DSPi, and a device connected now is disconnected. Before a device can pair again, forget this DSPi in that device's Bluetooth settings." Buttons **Forget Pairings** / **Cancel** |
| Pairings forgotten | Green line in the section | "Pairings forgotten. On each device, forget this DSPi before pairing it again." |
| Edits not yet applied | Apply row | "Unapplied changes", then "Saved to the device" or the refusal in orange |
| Not on local USB | Caption at the top, every control disabled | "Connect over USB to change these settings." Tooltip "Available over USB only." |

### Inputs page, Wi-Fi Inputs section

*Added 2026-12-17.* See 2.7.

| State | What shows | Copy |
|---|---|---|
| AirPlay on, advertised | Green dot beside the switch | **Advertised** |
| AirPlay on, auto switch off | Grey dot, line under the description | **Standby**, "Advertised only while it is the input" |
| AirPlay is the input | Green or yellow dot, switch disabled, lock line | **Playing** / **Waiting**, "In use as the input" (", switched here automatically") |
| AirPlay off | Switch off, no status | |
| VBAN stream name edited | Orange dot beside the field, the Settings save bar | "Unsaved changes", Revert, Save |
| VBAN on, listening | Green dot, stream name field and its note | **Listening**, "Auto Switch takes the input only for a stream with this name. Once VBAN is the input, any stream plays." |
| VBAN on, auto switch on, no name | Orange line under the empty field | "Auto Switch is on, but with no stream name it never switches to VBAN." |
| VBAN is the input | As AirPlay, name field still editable | **Playing** / **Waiting**, "In use as the input" |
| VBAN off | Switch off, no status, no name field | |
| Rows disagree on auto switch | Auto Switch off, extra line | "Set differently for each protocol. Changing it sets them all." |
| Protocol not built | Full row greyed, switch off and inert, no dot | "Not in this firmware" under the description |
| Write refused | Orange line under that row | The refusal text in 2.4 |
| No protocol available | Section hidden | |

### Device picker and status row

| State | Dot | Glyph | Notice / tooltip copy |
|---|---|---|---|
| USB | green | none | tooltip "Connected" (unchanged) |
| Wi-Fi, online | green | `wifi` | tooltip "Connected over Wi-Fi" |
| Wi-Fi, degraded (no reply for 4 s) | amber | `wifi.exclamationmark` | tooltip "The device is slow to answer over Wi-Fi" |
| Wi-Fi, offline (10 s) | red | `wifi.slash` | "Lost contact with the device over Wi-Fi." (existing hub wording) |
| USB lost | red | none | existing disconnected behaviour. No failover to Wi-Fi: the board is USB powered, so it has almost always lost power. It returns through auto-connect, on whichever link it appears, only while nothing else is picked. *Revised 2026-12-13.* |
| Back to USB (board on Wi-Fi plugged in) | green | glyph goes away | notice for 4 s: "Back on USB." |
| Token rejected | red | `wifi.slash` | "The device rejected this Mac's access token. Connect it over USB to set it up again." Recovery: plugging in USB opens Settings > Wireless with the token row highlighted and a **Set Up Again** button that regenerates. |
| Control switched off on device | red | `wifi.slash` | "Wi-Fi control is off on the device. Connect it over USB to turn it on." |

| In use by another controller (picked, or seen in DISCOVER) | red | none | Orange notice, up to two lines, with a small **Take Control** button after it: "<Name> is in use by <holder>." or "This DSPi is in use by <holder>." when the name is not known; "another controller" for an anonymous holder. Button tooltip "Disconnects <holder> and controls this DSPi from this Mac." *Added 2026-12-06.* |
| Control taken by another controller | red | none | Same slot and button: "Disconnected from <Name> because <holder> took control." or "Disconnected because <holder> took control of this DSPi." Terminal: nothing reconnects until Take Control, picking the device again or USB. |
| Open mode turned off while connected through it | red | `wifi.slash` | "This DSPi no longer allows any Console on the network. Connect it over USB to set up Wi-Fi control from this Mac." |
| Picker entry for a held device | | | Menu item subtitle (macOS 14+) "In use by <holder>" or "In use by another controller", on the device row or on its "via Wi-Fi" route. A hub route to the same serial is listed first and used silently. |
| Hub lost control (Link client) | | | The hub marks the device offline with `offline_reason` and `offline_holder`; Console as a client shows "<Hub> was disconnected because <holder> took control of this DSPi." or "<Hub> cannot reach this DSPi: it is in use by <holder>." |

The access messages are the strings in `WiFiAccessProblem.userMessage` (`WiFiWire.swift`) and `WiFiControlConflict.message(deviceName:)` (`LinkHub.swift`), so the core and the UI cannot drift. The conflict notice outranks every other notice in the row and shows whatever the link is, since it holds until the user acts.

### Wired-only controls over Wi-Fi

`WiFiWire.isRefusedOverWiFi(command, isSet:)` is the single test. Over Wi-Fi:

- UART/I2C configuration, firmware install and Wireless page writes are disabled up front, never refused after the fact. Since firmware 908d029 only the bootloader is wired-only, so pin pickers, clock and MCK settings, control surface bindings and factory reset work over Wi-Fi.
- A disabled control carries the tooltip "Available over USB only." Where a whole section is wired-only (Control Interfaces), one caption at the top of the section says "Connect over USB to change these settings." instead of a tooltip on every row.
- Firmware update: the update button stays visible and disabled with "Connect the device over USB to install firmware."
- The spectrum analyser keeps working: over Wi-Fi it reads bands per channel (`MEAS.RTA_BANDS`) instead of the USB-only bulk read. This needs a view-model change in the next pass.

## 4. Interaction and layout notes

- Stacked rows keep the icon, title and trailing-control columns aligned, as the existing helpers do.
- Motion: the glyph swap and dot colour change fade in 0.2 s, as other status changes do. No banner slides.
- No modal except the destructive confirmations (token replace, resets, open mode on) and the join sheet. Take Control has no confirmation: the notice already names who is disconnected, and the button's tooltip repeats it.
- The orange notice slot is for errors. Informational notices (a handover, back on USB) use the same slot in secondary colour, so they do not read as warnings. Assumption.

## 5. Scope and anti-goals

- In: the Wireless page, the Bluetooth Input section of the Inputs page, the join sheet, the picker glyph and route, dot states, notices, wired-only disabling.
- Out: Wi-Fi scan list, a per-device Wi-Fi diagnostics view (the bench counters in `RADIO.CTRL_STATUS`), multi-device hubs.
- Never: show or copy the token, keep the password, offer firmware install over Wi-Fi, render light mode.

## 6. Open decisions for the owner

1. Sidebar placement and title (Control > Wireless assumed). Bluetooth moved to Settings > Inputs on 2026-12-06 by owner decision; the title stays Wireless.
2. Whether picking "via Wi-Fi" while USB is plugged in should stick (needs a core change: USB currently always wins).
3. Forget paired devices: resolved 2026-12-06. `RADIO.WIFI_FORGET` scope 2 clears only the pairings; scope 1 is offered separately as Reset Wireless Settings.
4. Whether a Wi-Fi scan list belongs in the first version of the join sheet.
5. Signal word thresholds (good / fair / weak).
6. Whether informational notices may share the orange notice slot in a neutral colour.

## 7. Statistics: VBAN input

*Added 2026-12-17.* Stats for Nerds gains a "VBAN INPUT" section beside the AirPlay one, polled the same way: only while the input source is VBAN, on the 2 s cadence, reading `RADIO.VBAN_STATUS` (134 B) and `RADIO.WIFI_STATUS`. Model `VbanStreamStats`, view `VbanStatsSection` (`WirelessStats.swift`), on the shared `StatsSectionLabel` and `StatsStateRow`.

- **Rows.** Stream (state dot: Playing green, Settling yellow, Timing / Resyncing / Prefilling orange, No Stream and Not the input grey), Stream Name, Sender (address and port), Format (rate, channels), Packet Size, Playout, Latency ("250 ms, most 258"), Buffer (fill in ms), Underruns (with the silence in ms), Lost Packets, Late Packets, Reordered, Ignored Packets (duplicates, other senders, wrong format and malformed; the tooltip splits them), Longest Arrival Gap, Resyncs, Clock Trim, Wi-Fi Signal, Wi-Fi Channel, Wi-Fi Drops.
- **Settling.** While status flag 32 is set (the first 5 s of a stream, gap statistics held off) the state reads "Settling" and Longest Arrival Gap reads "Settling".
- **Not the input.** Bytes 1 to 131 are zero unless VBAN is the input (flag 4), so the section then shows only "Not the input" and "Counters show while VBAN is the input source." With the polling above this is the brief moment around a switch.
- **Clear Counters** (small button in the header, as Reset Watermarks) sends `RADIO.VBAN_STATUS` SET 1, shown only while VBAN is the input, since the firmware clears only then.

