# Wi-Fi device support: plan

*Written 2026-12-06 on branch `wifi-bluetooth`. Pass 1 (protocol registry, non-UI core, tests, UX shape) is done; pass 2 is the UI and app wiring.*

## How a device reaches the UI today, and where Wi-Fi fits

The view model drives one `CompositeTransport`. Its local side is `HubTransport`, which is session 1 on the in-process `LinkHub`. The hub attaches exactly one `HubDevice` at a time (today `USBHubDevice`), wraps it in a `CommandRouter` and `PollScheduler`, keys it in `DeviceRegistry` by serial (handle survives 60 s offline), relays its notifications through `NotifyRelay`, and shares it with Link clients. Refusals come back as `LinkStatus` and reach `DeviceRefusal.notice`.

Wi-Fi is added as a second kind of `HubDevice` under the same hub, not as a parallel transport, so ordering, locks, polls, attribution, Link sharing and the refusal path are reused unchanged. The router and poller sit on a `HubLinkSlot`, and the hub swaps the link inside the slot: USB wins, Wi-Fi takes over within 2 s of a USB detach under the same handle and serial, and USB takes back when it returns. The view model never sees `isConnected` go false during a swap; it gets a RESYNC (synthetic BULK_INVALIDATED) and re-reads.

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
| Hub failover and Link | `WiFi/WiFiFailover.swift` (`WiFiLinkCoordinator`), `Link/LinkHub.swift`, `Link/HubTransport.swift`, `Link/HubDevice.swift`, `Link/LinkMessages.swift`, `Link/LinkSessionHandler.swift`, `Link/DeviceTransport.swift` (`isUDPSourced`), `Constants.swift` (`PARAM_SRC_UDP`) | done |
| App plumbing | `Info.plist` (`_dspi._udp`, usage text), `DSPi_ConsoleApp.swift` (lazy Wi-Fi objects, `startWiFiLinks()`, launch guards), `USBDevice.swift` (`DSPI_NO_HARDWARE`) | done |
| UI | Settings > Wireless, join sheet, picker glyph and route, dot states, wired-only disabling, RTA per-channel fallback | pass 2, see `wifi_device_ux_shape.md` |

## Behaviour, briefly

- **Requests.** One in flight per device, random starting seq, same seq and bytes on resend every 250 ms, 4 sends, then TIMEOUT. AUTH (0x08) and DISABLED (0x09) read as NO_DEVICE to callers and set a `WiFiAccessProblem` ("access token rejected" / "Wi-Fi control is off"). After AUTH nothing more is sent with that token.
- **Refusals.** `WiFiWire.isRefusedOverWiFi` refuses USB-only commands and wired-only or SET-USB-only SETs locally as VC_ERR_BLOCKED, so they go down the existing refusal path and the UI can disable them first.
- **Bulk.** `STORE.ALL_PARAMS` becomes 512 B `STORE.ALL_PARAMS_CHUNK` transfers with wValue = offset. A resent chunk answered VC_ERR_STATE means the reply to the last chunk was lost and the session closed: the read restarts at offset 0.
- **Notifications.** HELLO at once and every 3 s while wanted. Datagrams feed the hub's `ingest`. Over Wi-Fi the firmware tags our writes PARAM_SRC_UDP (10), which the hub attributes.
- **Liveness.** Degraded after 4 s of silence, offline after 10 s. Offline or an access problem while attached is a normal drop.
- **Identity.** The serial (16 upper-case hex, compared exactly) from DISCOVER payload bytes 48 to 63 or TXT `sn`. A 48-byte reply or no `sn`: match the MAC recorded over USB. The path then reads `SYS.SERIAL` and attaches only on an exact match. A device with no stored token is never contacted.
- **Token.** 8 bytes from `SecRandomCopyBytes`, Keychain only, keyed by serial. A remote Link session's SET of any RADIO page command is refused DENIED whatever its role. Radio settings are local only, and GETs stay readable. Adoption asks before replacing a token this Mac does not hold.
- **Link.** `link: "wifi"` in device.list and device.changed. `fw.install` on a Wi-Fi device answers `unsupported`.

All tunable numbers live in `WiFiTuning` (`WiFiWire.swift`).

## Order for pass 2

1. Settings > Wireless page on `WiFiAdoption`, behind `SettingsCategory.isAvailable` = RADIO page present.
2. Call `AppState.startWiFiLinks()` once any device is adopted (and at launch when records exist), and `wifiLinks.recordsChanged()` after adoption or forget.
3. Status row: `HubTransport.currentLink`, liveness dot, failover notices.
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
| `WiFiFailoverTests` | USB to Wi-Fi and back with the same handle and no disconnect, failed failover, access problem, notification gating and attribution, remote CTRL_TOKEN denied, fw.install unsupported, `link: "wifi"`, untokened devices never contacted, merged device list |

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
4. Decided: the hub retries every `WiFiTuning.reconnectInterval` (3 s) through the 60 s grace after a failed failover or a drop. It never retries a device another controller holds (see "One network controller").
5. The hub attaches one device at a time, so only the selected Wi-Fi device is shared with Link clients. Multi-device hub support is out of scope here.
6. Decided, revised 2026-12-06: discovery runs when a device is adopted on this Mac (from the first adoption, and at launch when records exist) or when Settings > Networking > "Find hubs automatically" is on. The second case lists open-mode devices with no token stored here, and a Mac with neither never sends a DISCOVER.
7. UX questions are in `wifi_device_ux_shape.md` section 6.

## One network controller

*Last updated: 2026-12-06*

The firmware (after `cd89c0c`, see its `current_architecture.md` "One network controller") lets one client control a device over UDP at a time. Console follows it as below.

**Identity.** `WiFiClientIdentity`: 8 random bytes made once per install and kept in UserDefaults (`wifiClientID`, never all zero), and the Mac's Computer Name cut to 24 UTF-8 bytes on a character boundary. Every HELLO carries the 33-byte payload (ID, name, flags with bit 0 = take control). The same install reclaims silently from a new socket.

**Engine.** `UDPControlLink` sends HELLO first on every new socket, and a guard HELLO before any request after `WiFiTuning.reclaimAfter` (8 s) of silence, so a lapse (10 s on the device) is noticed before a request runs. Keepalive is unchanged: HELLO every 3 s while notifications are wanted, otherwise a GET after 3 s quiet. Resends stay at 250 ms x 4. IN_USE before this socket ever held control is `.inUse(holder:)`. IN_USE after holding it, or the `A5 41` notice, is `.controlTaken(by:)`. Both are terminal: `send()` refuses everything until the user acts. BYE (0x21) is sent once, unacknowledged, when the link is released while holding control: on quit, on switching device, on switching to USB and when Wi-Fi control is turned off.

**No ping-pong.** Three layers. The engine's terminal states (`inUse`, `controlTaken`, `tokenRejected`, `openModeOff`). The hub's `wifiHeldElsewhere` ledger by serial, checked before every retry, failover and USB-detach failover. The coordinator's DISCOVER holder view, so a device shown as held receives no datagram unless the user takes control. Only the user picking the device (one plain HELLO), Take Control (HELLO with the take flag) or a USB attach of that serial clears the ledger. Nothing reconnects on a timer.

**Routes.** A free device keeps USB, then this Mac's Wi-Fi, then a hub. A held device's own Wi-Fi entry ranks after hubs, so a hub that reaches the same serial is used silently. A hub that loses control publishes the device offline with `offline_reason` (`wifi_control_taken` or `wifi_in_use`) and `offline_holder`, and does not try to get it back.

**Take Control.** Clears the ledger, sends HELLO with the take flag and does a full state read (the normal RESYNC) before the device shows as connected. A chunked transfer interrupted by a takeover is restarted at offset 0 by the new holder. If the device has become free meanwhile, the take simply claims it.

**Open mode.** RADIO.CTRL_CONFIG bit 0x04, set over USB only from Settings > Wireless. The DISCOVER reply's byte 64 bit 0 marks an open device (65 bytes or more); byte 7 alone is never read as open mode. Open devices are contacted with a zero token. AUTH on a zero token means open mode went off (`.openModeOff`).

**Old firmware.** A 33-byte HELLO is accepted and its payload ignored, a 64-byte DISCOVER carries no control fields and BYE is dropped, so everything works as before.

**Tests.** `WiFiControlWireTests` (9), `WiFiControlEngineTests` (15) and `WiFiControlHubTests` (15) cover: DISCOVER 64 / 65 / 97 bytes and byte 7 ignored, HELLO layout and name truncation, holder name sanitising, the notice, a second controller refused and left silent, take with notice, a lost notice then IN_USE, two takeovers in quick succession, take when free, reclaim from a new socket, sleep past the lapse to a free or held device, reboot, BYE on stop, kicked mid-bulk with the taker at offset 0, old firmware, open mode and its loss, in-use listed and not contacted, no retry once kicked, failover meeting a held device, a notice for a device that is not the current one, USB clearing the ledger, hub route preferred and the Link offline reason. `WiFiAdoptionTests` covers the open-mode switch keeping the other bits and the port, refusal off USB and set-up keeping open mode.
