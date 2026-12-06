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
4. Decided: the hub retries every `WiFiTuning.reconnectInterval` (3 s) through the 60 s grace after a failed failover or a drop.
5. The hub attaches one device at a time, so only the selected Wi-Fi device is shared with Link clients. Multi-device hub support is out of scope here.
6. Decided: discovery runs only once a device has been adopted on this Mac. It starts when the first adoption completes, and at launch when records exist.
7. UX questions are in `wifi_device_ux_shape.md` section 6.
