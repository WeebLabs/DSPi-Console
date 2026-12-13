# Wi-Fi device support: plan

*Written 2026-12-06 on branch `wifi-bluetooth`. Pass 1 (protocol registry, non-UI core, tests, UX shape) is done; pass 2 is the UI and app wiring.*

## How a device reaches the UI today, and where Wi-Fi fits

The view model drives one `CompositeTransport`. Its local side is `HubTransport`, which is session 1 on the in-process `LinkHub`. The hub attaches exactly one `HubDevice` at a time (today `USBHubDevice`), wraps it in a `CommandRouter` and `PollScheduler`, keys it in `DeviceRegistry` by serial (handle survives 60 s offline), relays its notifications through `NotifyRelay`, and shares it with Link clients. Refusals come back as `LinkStatus` and reach `DeviceRefusal.notice`.

Wi-Fi is added as a second kind of `HubDevice` under the same hub, not as a parallel transport, so ordering, locks, polls, attribution, Link sharing and the refusal path are reused unchanged. The router and poller sit on a `HubLinkSlot`, and the hub swaps the link inside the slot for a handover: between Wi-Fi and Bluetooth, and from either to USB when the same board is plugged in (make before break). The view model never sees `isConnected` go false during a handover; it gets a RESYNC (synthetic BULK_INVALIDATED) and re-reads.

*Revised 2026-12-13.* A lost USB is a plain detach, never a handover to Wi-Fi or Bluetooth: the board is USB powered, so losing USB almost always means it lost power. It comes back through ordinary auto-connect (`LinkHub.autoConnectIfIdle`, USB first, then Wi-Fi, then Bluetooth), which acts only while nothing is attached or picked, and prefers the last attached board. A person's pick is never replaced by a returning board.

Console waits for its board only after a drop it expects. Every other drop is an unplug: ordinary auto-connect proceeds at once, to another USB board, then Wi-Fi, then Bluetooth, then a remote. A drop is expected after a `SYS.ENTER_BOOTLOADER` sent through the hub by any session (`LinkHub.submit`), the legacy 1.1.6 bootloader request (`HubTransport.enterLegacyBootloader`), a USB drop while `FirmwareInstallActivity` is active, and a Mac sleep (`NSWorkspace` willSleep, then didWake, since every board re-enumerates on wake). No other Console command reboots the board: `RADIO.RESTART` restarts only the radio, and `STORE.FACTORY_RESET` does not reboot. The wait lasts 15 s from the drop or the wake (`expectedReturnWindow`), which covers a reboot or a wake re-enumeration; a firmware install holds it for as long as the install runs. The registry's 60 s offline retention for hub clients is separate and unchanged.

The wait has one source, `LinkHub.awaitedSerial`: the expected board while it is gone. Wi-Fi and Bluetooth auto-connect, the composite's remote auto-select and USB all follow it. USB keeps a dropped board selected and listed, and the hub calls `USBDevice.stopWaiting(unlessFor:)` on every drop, every USB list change and every change of the awaited serial, so USB lets go at once unless that board is awaited. An awaited board reopens on any port when it re-enumerates; another board, even one newly plugged in, waits for the window or a pick. Any pick by a person (USB, Wi-Fi, Bluetooth or a remote) ends the wait at once.

## Pieces and files

| Piece | Files | State |
|---|---|---|
| Registry refresh | `Protocol/dspi_commands.json`, `Protocol/legacy_map.json`, `Protocol/README.md`, `DSPi Console/VendorCommands.swift` (generated), `Tools/VendorProtocol/gen-vendor-commands.swift` and `VendorCommand.swift` (new `WIRED_ONLY` flag), `Link/policy/commands.json` (40 rows) | done |
| Shared framing and tuning | `WiFi/WiFiWire.swift` (frames, statuses, `WiFiTuning`, DISCOVER/TXT parsers, `WiFiIdentityField`, `isRefusedOverWiFi`), `WiFi/WiFiDevicePath.swift` (hub contract) | done |
| UDP transport | `WiFi/UDPControlLink.swift` (engine), `WiFi/WiFiDeviceLink.swift` (HubDevice + WiFiDevicePath), `WiFi/WiFiDeviceTransport.swift` (standalone DeviceTransport) | done |
| Discovery | `WiFi/WiFiDiscovery.swift` (NWBrowser `_dspi._udp`, DISCOVER to 255.255.255.255 and each directed broadcast, merge) | done, not started at launch |
| Token store and records | `WiFi/WiFiTokenStore.swift` (Keychain, by serial), `WiFi/WiFiDeviceRecords.swift` (serial, MAC, port, last host in UserDefaults) | done |
| Adoption over USB | `WiFi/WiFiAdoption.swift` (state machine for the Settings page) | done, no UI |
| One network controller | `WiFi/WiFiClientIdentity.swift` (new), `WiFi/WiFiWire.swift` (HELLO identity, BYE, IN_USE, control-taken notice, DISCOVER control fields), `WiFi/UDPControlLink.swift`, `Link/LinkHub.swift` (`wifiHeldElsewhere`, `WiFiControlConflict`), `Link/DeviceRegistry.swift` (`LinkOfflineReason`), `WiFi/WiFiAdoption.swift` (open mode) | done, see "One network controller" below |
| Hub links and Link | `WiFi/WiFiLinkCoordinator.swift`, `Link/LinkHub.swift`, `Link/HubTransport.swift`, `Link/HubDevice.swift`, `Link/LinkMessages.swift`, `Link/LinkSessionHandler.swift`, `Link/DeviceTransport.swift` (`isUDPSourced`), `Constants.swift` (`PARAM_SRC_UDP`) | done |
| App plumbing | `Info.plist` (`_dspi._udp`, usage text), `DSPi_ConsoleApp.swift` (lazy Wi-Fi objects, `startWiFiLinks()`, launch guards), `USBDevice.swift` (`DSPI_NO_HARDWARE`) | done |
| UI | Settings > Wireless, join sheet, picker glyph and route, dot states, wired-only disabling, RTA per-channel fallback | pass 2, see `wifi_device_ux_shape.md` |

## Behaviour, briefly

- **Requests.** Two lanes per device, see "Delivery classes and timing". Reliable requests go one at a time, random starting seq, same seq and bytes on resend at 150, 300, 600 and 1200 ms, then TIMEOUT. Display polls are sent once and dropped at a 200 ms deadline. AUTH (0x08) and DISABLED (0x09) read as NO_DEVICE to callers and set a `WiFiAccessProblem` ("access token rejected" / "Wi-Fi control is off"). After AUTH nothing more is sent with that token.
- **Refusals.** `WiFiWire.isRefusedOverWiFi` refuses USB-only commands and wired-only or SET-USB-only SETs locally as VC_ERR_BLOCKED, so they go down the existing refusal path and the UI can disable them first.
- **Bulk.** `STORE.ALL_PARAMS` becomes 512 B `STORE.ALL_PARAMS_CHUNK` transfers with wValue = offset. A resent chunk answered VC_ERR_STATE means the reply to the last chunk was lost and the session closed: the read restarts at offset 0.
- **Notifications.** HELLO at once and every 3 s while wanted. Datagrams feed the hub's `ingest`. Over Wi-Fi the firmware tags our writes PARAM_SRC_UDP (10), which the hub attributes.
- **Liveness.** Degraded after 4 s of silence, offline after 10 s, measured from the last reply on either lane. A timed-out request or a dropped poll never changes the state by itself. Offline or an access problem while attached is a normal drop.
- **Identity.** The serial (16 upper-case hex, compared exactly) from DISCOVER payload bytes 48 to 63 or TXT `sn`. A 48-byte reply or no `sn`: match the MAC recorded over USB. The path then reads `SYS.SERIAL` and attaches only on an exact match. A device with no stored token is never contacted.
- **Token.** 8 bytes from `SecRandomCopyBytes`, Keychain only, keyed by serial. A remote Link session's SET of any RADIO page command is refused DENIED whatever its role. Radio settings are local only, and GETs stay readable. Adoption asks before replacing a token this Mac does not hold.
- **Link.** `link: "wifi"` in device.list and device.changed. `fw.install` on a Wi-Fi device answers `unsupported`.

All tunable numbers live in `WiFiTuning` (`WiFiWire.swift`).

## Order for pass 2

1. Settings > Wireless page on `WiFiAdoption`, behind `SettingsCategory.isAvailable` = RADIO page present.
2. Call `AppState.startWiFiLinks()` once any device is adopted (and at launch when records exist), and `wifiLinks.recordsChanged()` after adoption or forget.
3. Status row: `HubTransport.currentLink`, liveness dot, handover notices.
4. Disable wired-only controls via `isRefusedOverWiFi`. Firmware install disabled over Wi-Fi.
5. RTA: per-channel `MEAS.RTA_BANDS` when `MEAS.RTA_BANDS_ALL` is refused.
6. Bench test on the Pico W (owner).

## Testing

Unit tests only, run with the test host kept off the plugged-in board:

```
DEVELOPER_DIR=/Applications/Xcode-26.2.0.app/Contents/Developer TEST_RUNNER_DSPI_NO_HARDWARE=1 \
  xcodebuild test -project "DSPi Console.xcodeproj" -scheme "DSPi Console" -destination 'platform=macOS'
```

| Suite | Covers |
|---|---|
| `WiFiWireTests` | framing, DISCOVER 48 B / 64 B / longer, TXT with and without `sn`, status mapping, wired-only rule |
| `WiFiTransportTests` with `WiFiFakeDevice` (127.0.0.1 only) | resend on same seq, SET dedupe, GET rerun, timeout after 4 sends, one in flight, random seq, AUTH and DISABLED, local BLOCKED with no datagram, bulk 5920 B, lost last chunk restart, bulk SET, HELLO, notification delivery, peer expiry and re-registration, liveness, identity mismatch |
| `WiFiDiscoveryTests` | directed broadcasts (VPN tunnel skipped), DISCOVER destinations through an injected socket, merge and de-dupe, expiry, Bonjour withdrawal |
| `WiFiTokenStoreTests`, `WiFiAdoptionTests` | Keychain round trip under a test service, adoption happy path and every error, token replace confirmation, rollback on failed token write, busy retry, passphrase never in state |
| `WiFiControlWireTests`, `WiFiControlEngineTests`, `WiFiControlHubTests` | the one-controller rules against `WiFiFakeDevice`, which models the firmware's holder rules (`tools/radio_test/ctrl_wire_test.c` is the reference): see "One network controller" |
| `WiFiDeliveryTests` with seeded loss, delay, jitter and spikes in `WiFiFakeDevice` | a poll sent once and dropped at its deadline, only plain GETs disposable, late and reordered replies never misattributed, a lost poll never delays a SET, polls flowing while a SET resends, SETs exactly once under loss, dropped polls never mark the device offline, a dead device offline on the same clock, IN_USE and the control-taken notice terminal on a poll, HELLO before any poll, the router's Wi-Fi poll bypass, measured frame delivery before and after |
| `WiFiWiredOnlyTests`, `WiFiCommandSetTests`, `WiFiHubCommandSetTests`, `RtaWiFiChunkTests` | every wired-only command refused locally with no datagram, pin pickers driven by the registry flag alone, BLOCKED and timeout worded apart, SYS.PAGE_COMMANDS read over Wi-Fi directly and through the hub, a USB router keeping a poll in order, a lost RTA chunk abandoning the frame |
| `WiFiLinkHubTests` | a USB unplug is a detach with no Wi-Fi traffic, the board returning through auto-connect as an arrival, an auto-connected board moving to USB in place, another USB board replacing it, access problem, notification gating and attribution, remote CTRL_TOKEN denied, fw.install unsupported, `link: "wifi"`, untokened devices never contacted, merged device list |

Not tested: real Network.framework browse and broadcast on a LAN, the Keychain under a signed release build, the real device. The owner tests on hardware.

## Pass 2 decisions

*Last updated: 2026-12-06*

- A device is listed once by serial, with the route in use: USB, then this Mac's own Wi-Fi link ("via Wi-Fi"), then a hub. An advert for a device with no token on this Mac is not listed at all unless the device is reachable another way.
- No re-sharing: the hub's device.list carries USB and Wi-Fi devices it attached, never a device received from another hub (`WiFiNoReshareTests`).
- The hub caps polls over a Wi-Fi leg at `WiFiTuning.maxPollRequestsPerSecond` (50) in aggregate, scaling every session's granted rate by one factor. Clients asking for more get less, not errors.
- Remote devices carry the hub's link kind, so a client sees up front that firmware install and wired-only commands are unavailable when the hub reaches the device over Wi-Fi. The bundled web client does not show this yet.
- `WiFiAdoption.refresh()` is GETs only and runs over any route, so the read-only Wireless page shows real values over Wi-Fi.
- No "forget Bluetooth bonds" control: the firmware has no command for it.
- RTA over Wi-Fi needs no change. `RTA_BANDS_ALL` falls back to per-channel reads and 1024-point bin frames arrive in three 256 B offset reads. A frame republished mid-read can tear twice in a row on a slow LAN, which the firmware would fix by snapshotting at offset 0.

## Open questions for the owner

1. Decided: Console always sends HELLO, with no `CTRL_STATUS` check and no `notify` field.
2. Decided: no. Every RADIO page SET from a remote session is DENIED.
3. DSPi-Link's own `policy/commands.json` needs the 40 rows added here (every RADIO and new DIAG GET `read`, every SET `config`), plus the PWM rows Console already carries. Console's copy was edited ahead of it.
4. Decided: the hub retries every `WiFiTuning.reconnectInterval` (3 s) through the 60 s grace after a wireless drop. A USB unplug starts no retry (revised 2026-12-13). It never retries a device another controller holds (see "One network controller").
5. The hub attaches one device at a time, so only the selected Wi-Fi device is shared with Link clients. Multi-device hub support is out of scope here.
6. Decided, revised 2026-12-06: discovery runs when a device is adopted on this Mac (from the first adoption, and at launch when records exist) or when Settings > Networking > "Find hubs automatically" is on. The second case lists open-mode devices with no token stored here, and a Mac with neither never sends a DISCOVER.
7. UX questions are in `wifi_device_ux_shape.md` section 6.

## One network controller

*Last updated: 2026-12-06*

The firmware (after `cd89c0c`, see its `current_architecture.md` "One network controller") lets one client control a device over UDP at a time. Console follows it as below.

**Identity.** `WiFiClientIdentity`: 8 random bytes made once per install and kept in UserDefaults (`wifiClientID`, never all zero), and the Mac's Computer Name cut to 24 UTF-8 bytes on a character boundary. Every HELLO carries the 33-byte payload (ID, name, flags with bit 0 = take control). The same install reclaims silently from a new socket.

**Engine.** `UDPControlLink` sends HELLO first on every new socket, and a guard HELLO before any request after `WiFiTuning.reclaimAfter` (7 s) of silence, so a lapse (10 s on the device) is noticed before a request runs. Keepalive is unchanged: HELLO every 3 s while notifications are wanted, otherwise a GET after 3 s quiet. Resends follow `WiFiTuning.resendSchedule` (see "Delivery classes and timing"). IN_USE before this socket ever held control is `.inUse(holder:)`. IN_USE after holding it, or the `A5 41` notice, is `.controlTaken(by:)`. Both are terminal: `send()` refuses everything until the user acts. BYE (0x21) is sent once, unacknowledged, when the link is released while holding control: on quit, on switching device, on switching to USB and when Wi-Fi control is turned off.

**No ping-pong.** Three layers. The engine's terminal states (`inUse`, `controlTaken`, `tokenRejected`, `openModeOff`). The hub's `wifiHeldElsewhere` ledger by serial, checked before every retry, handover and automatic connect. The coordinator's DISCOVER holder view, so a device shown as held receives no datagram unless the user takes control. Only the user picking the device (one plain HELLO), Take Control (HELLO with the take flag) or a USB attach of that serial clears the ledger. Nothing reconnects on a timer.

**Routes.** A free device keeps USB, then this Mac's Wi-Fi, then a hub. A held device's own Wi-Fi entry ranks after hubs, so a hub that reaches the same serial is used silently. A hub that loses control publishes the device offline with `offline_reason` (`wifi_control_taken` or `wifi_in_use`) and `offline_holder`, and does not try to get it back.

**Take Control.** Clears the ledger, sends HELLO with the take flag and does a full state read (the normal RESYNC) before the device shows as connected. A chunked transfer interrupted by a takeover is restarted at offset 0 by the new holder. If the device has become free meanwhile, the take simply claims it.

**Open mode.** RADIO.CTRL_CONFIG bit 0x04, set over USB only from Settings > Wireless. The DISCOVER reply's byte 64 bit 0 marks an open device (65 bytes or more); byte 7 alone is never read as open mode. Open devices are contacted with a zero token. AUTH on a zero token means open mode went off (`.openModeOff`).

**Old firmware.** A 33-byte HELLO is accepted and its payload ignored, a 64-byte DISCOVER carries no control fields and BYE is dropped, so everything works as before.

**Tests.** `WiFiControlWireTests` (9), `WiFiControlEngineTests` (15) and `WiFiControlHubTests` (15) cover: DISCOVER 64 / 65 / 97 bytes and byte 7 ignored, HELLO layout and name truncation, holder name sanitising, the notice, a second controller refused and left silent, take with notice, a lost notice then IN_USE, two takeovers in quick succession, take when free, reclaim from a new socket, sleep past the lapse to a free or held device, reboot, BYE on stop, kicked mid-bulk with the taker at offset 0, old firmware, open mode and its loss, in-use listed and not contacted, no retry once kicked, a USB unplug leaving a held device alone with no prompt, a notice for a device that is not the current one, USB clearing the ledger, hub route preferred and the Link offline reason. `WiFiAdoptionTests` covers the open-mode switch keeping the other bits and the port, refusal off USB and set-up keeping open mode.

## Delivery classes and timing

*Last updated: 2026-12-07*

**Why.** Every Wi-Fi request used to be reliable and ran one at a time, both in `UDPControlLink` and in the hub's `CommandRouter`. On a radio shared with Bluetooth audio, a lost meter or spectrum read held everything behind it for a resend interval, so SETs waited behind display polls and the poll timer coalesced ticks. Frames arrived in bursts with long gaps.

**Two classes.** Reliable covers SETs, one-off reads, bulk transfers, HELLO and BYE. They resend on the same seq and run one at a time, because the firmware keeps one SET dedupe record and a resend of an earlier SET after a later one would run it twice. Disposable covers periodic display polls (`WiFiPollClass.displayTelemetry`). Each is sent once, waits at most `pollDeadline`, and a lost or late one is dropped without a word. The display keeps its last value. At most one poll and one reliable request are outstanding, which the firmware's single 640 B packet buffer allows. Each datagram is answered on its own seq, and a GET never touches the dedupe record. A reply that matches neither outstanding seq is counted as stale and ignored, so a late reply is never taken for a later request.

**Where polls are marked.** `DeviceTransport.poll` and `pollData` (default: the ordinary read, so USB is unchanged) set `LinkCmdRequest.disposable`, an in-process flag. Over Wi-Fi the router sends such a GET beside its ordered queue through `HubDevice.executePoll`. A remote Link session cannot mark a request, so its display-telemetry GETs are treated as polls by command. The hub-client protocol is unchanged. `PollScheduler` uses `executePoll` as well.

**Disposable polls.** MEAS.LEVELS, RTA_BANDS, RTA_BANDS_ALL, RTA_BINS, RTA_STATUS and RTA_CONFIG, SIGGEN_STATUS (Test Signals page), DYN.LIMITER_METERS, FX.UPMIX_STATUS, FX.SUBHARM_METER, SYS.SYSTEM_STATUS (the sample-rate read in the status poll), and the Stats page reads (OUTPUT.LATENCY_STATUS, SYS.PIPELINE_STATS, SYS.USB_AUDIO_STATUS, SYS.SPDIF_TX_STATS, CLOCK.I2S_SLAVE_STATUS, SYS.BUFFER_STATS, OUTPUT.ADAT_TX_STATUS, INPUT.LG_SOUND_SYNC_STATUS, INPUT.SPDIF_RX_STATUS). A lost RTA_BINS chunk abandons that frame. A frame torn by a republish between chunks is still caught by its seq header and trailer and read once more.

**Liveness.** Measured from the last reply on either lane. Dropped polls alone never degrade or drop the link: the keepalive HELLO or GET is reliable and keeps it honest. A dead device goes degraded at 4 s and offline at 10 s, as before. A poll that finds HELLO due is dropped and the HELLO goes first, so a poll never claims control on its own.

| Figure | Before | After | Basis |
|---|---|---|---|
| Reliable resends | 250 ms x 4 (1.0 s) | 150, 300, 600, 1200 ms (2.25 s) | the firmware's own client, `tools/dspi_test/device.py` `UDP_RETRY_S` |
| Poll deadline | none, polls were reliable | 200 ms | 170 ms spikes measured under Bluetooth load, plus margin |
| `reclaimAfter` | 8 s | 7 s | 7 s + 2.25 s stays under the device's 10 s holder lapse |
| HELLO keepalive | 3 s | 3 s | the 2.25 s budget ends inside it, so HELLOs never pile up |
| Degraded / offline | 4 s / 10 s | 4 s / 10 s | unchanged |
| Router timeout over Wi-Fi | 2 s | 2.75 s (`reliableBudget` + 0.5 s) | must outlast the reliable schedule; USB keeps 2 s |
| Connect window, retry, offline grace | 2 s, 3 s, 60 s | unchanged | not tied to the schedule |
| `bulkTimeout`, Link `requestTimeout` | 5 s, 10 s | unchanged | both outlast 2.25 s |
| `maxPollRequestsPerSecond` | 50 | 50 | no extra load: one send per poll, never a resend |

**Measured** (`WiFiDeliveryTests.testFrameDeliveryUnderBluetoothLikeConditions`, fake device, 6 s per seed, 60 ms poll tick with a meter then a spectrum read, a SET every 100 ms, 2.5 % loss each way, 48 +/- 20 ms, 4 % spikes of 170 ms). Across three seeds the meter and spectrum rates rose from 4.1-5.3 frames/s to 6.2-7.9 frames/s, and the worst SET fell from 368-576 ms to 182-222 ms. The longest display gap stayed between 0.27 and 0.81 s in both: it is set by runs of lost datagrams, which no delivery rule can fill. The device itself was not measured.

## Telemetry push

*Last updated: 2026-12-07 (13-byte header with epoch)*

**What.** Firmware with `RADIO.TELEMETRY` (wire format: firmware `current_architecture.md`, "Telemetry push") sends the holder one datagram per refresh carrying the replies of eight display GETs: MEAS.LEVELS, RTA_BANDS per channel, RTA_STATUS, DYN.LIMITER_METERS, FX.SUBHARM_METER, FX.UPMIX_STATUS, SYS.SYSTEM_STATUS and MEAS.SIGGEN_STATUS. `WiFiTelemetry` (one per `WiFiDeviceLink`) subscribes and keeps the latest copy of each section.

**Routing.** The pollers are unchanged. `WiFiDeviceLink.executePoll` asks `WiFiTelemetry.serve` first: a covered (command, wValue) with a fresh pushed copy is answered from it, cut to wLength as the GET would be, and no datagram goes out. Anything else, and every covered read without a fresh copy, is polled as before. The section is the GET reply byte for byte, so `fetchStatus`, `SpectrumAnalyser.tick`, `pollLimiter`, `fetchSubharmMeter`, `fetchUpmixStatus`, `fetchSampleRate` and `fetchSiggenStatus` decode it with their own code. Remote Link sessions polling through this hub are served the same way.

**What is subscribed.** Whatever the display reads. Each covered poll marks its key as wanted for three of its own periods, at least 1 s, so the subscription follows page changes, RTA channel changes and the analyser going off without any view knowing about it. Sections 3, 7 and 8 (polled every 0.3 s or slower) ride the slow mask with divider 4, 240 ms at the 60 ms interval. Nothing read for 1 s: interval 0 unsubscribes.

**Idle analyser.** The firmware omits section 2 while the analyser is idle and never arms it from a push; only a polled RTA_BANDS GET arms it. A refresh that carries section 3 but no section 2 (with its matching part 0, when split) therefore drops the cached bands, so the view's next band read goes out as a GET and arms the analyser exactly as the polled path always has. When the view lets go it stops reading bands before sending RTA_STOP, so nothing re-arms it. Console no longer drops section 2 ahead of an RTA_STOP: pushes cannot arm the analyser, and the device leaves section 2 out after the STOP anyway.

**Rules.**

| Rule | Value |
|---|---|
| Interval | 60 ms (`WiFiTuning.telemetryInterval`), the view model's meter tick |
| Support | the RADIO page of SYS.PAGE_COMMANDS, read once per link generation; a SET answered unknown, direction, address or blocked also ends it for that generation |
| Subscribe | when holding control and something covered is read; again after every claim the engine sees (connect, take, reclaim, a HELLO after silence) |
| Keepalive | the same SET every 3 s, which also repairs a subscription the device dropped unseen |
| Stall | no push for 1 s: covered reads poll again, and the SET is retried after 0.5, 1, 2, 4, 8, 15, then 30 s; a push resets the backoff |
| Serve | only while holding control and pushes are arriving; a copy older than 1 s (1.24 s for slow sections) is polled instead |
| Epoch | the u8 at header byte 12 names the subscription; it changes on every unsubscribed-to-subscribed step and wraps 255 to 0, so epochs are only compared for equality. After a subscribing SET everything is dropped until the reply; the first push after the reply supplies the epoch, and a GET of `RADIO.TELEMETRY` (epoch at byte 11, next seq at 12-13) after every subscribing SET, keepalive included, confirms or corrects it. A push of another epoch is dropped |
| Order | within an epoch, a seq ahead of the last taken by less than half the u16 space is taken; anything else is a duplicate or late and dropped. Device time plays no part. A GET showing a next seq behind the last taken under the same epoch value (a reboot that landed on the same number) restarts ordering |
| Two parts | each datagram is applied as it arrives; a lost part 1 leaves its sections to age out into polling |

**Liveness.** A push counts as hearing from the device, so meters served by pushes keep the link online. Holder lapse still needs requests: the SET keepalive and the HELLO keepalive provide them.

**Tests.** `WiFiTelemetryWireTests` (5) and `WiFiTelemetryTests` (22) against `WiFiFakeDevice`, which emulates the firmware's schedule, split, slow divider, epoch, idle-analyser omission and holder-change end. They cover an epoch wrap with a late datagram of the previous epoch, and silent reboots landing on the same and on another epoch value.

## Capabilities and wired-only commands over Wi-Fi

*Last updated: 2026-12-07*

**Command set.** Over Wi-Fi the transport reads SYS.PAGE_COMMANDS once per attachment (`DeviceTransport.prepareCapabilities`, called after connect), so `implements` answers for the board on the far end. Before this, every Wi-Fi transport answered nil and Settings > Wireless stayed hidden. All the RADIO GETs that page reads are permitted over UDP.

**Wired-only.** The registry flags alone decide what Wi-Fi may send (`WiFiWire.isRefusedOverWiFi`). The pin pickers read the same rule through `PinFunction.pinSetCommand`, so a registry refresh is enough to enable a command. A BLOCKED refusal reads "available over USB only" and a timeout reads "the device did not answer". A refused or timed-out pin change re-reads the device so the picker shows its real value.

