# DSPi Link Protocol Specification

*Version: 1.3 (draft)*
*Status: draft. Version 1.3 tracks DSPi firmware 1.1.7, whose vendor commands are paged. The full feature set needs 1.1.7 beta 4 or later, and earlier 1.1.7 betas still attach (section 10). dspi-link-js, the ESP32 bridge (`spec/esp32_bridge_spec.md`) and DSPi Console implement 1.3*
*Last updated: 2026-12-24 (the change history is in section 13)*

DSPi Link is the local-network protocol through which a **hub** (DSPi Console
in gateway mode, or a standalone bridge such as an ESP32 wired to a DSPi over
UART) shares one or more DSPi devices with **clients** (DSPi Console on another
machine, a web page served by the hub, or a mobile app). This document is
self-contained: a hub or client can be implemented from it plus the firmware's
vendor command catalogue (`Documentation/commands.md` in the firmware repo,
with the machine-readable registry `Documentation/protocol/dspi_commands.json`)
and the notification spec (`notification_protocol_v2_spec.md`). No DSPi Console
source is required.

Commands are written `PAGE.NAME` (for example `ROUTE.MASTER_VOLUME`) with
their 16-bit command ID in brackets. Firmware 1.1.6 and older used single
8-bit opcodes, written `REQ_NAME` with the opcode; this document names them
only where it describes what a hub does with such a device.

---

## 1. Design principles

1. **Tunnel the vendor surface; do not re-model it.** Every DSPi feature is
   already reachable as `(bRequest, wValue, wIndex, wLength, payload)` over
   USB, UART and I2C with full parity, and over Wi-Fi on boards with a radio
   apart from bootloader entry and the USB-only commands. Link carries that same shape byte for
   byte. When the firmware adds a command, every hub and client can use it
   with no change to this protocol. The hub never interprets command payloads,
   apart from one bit it reads to authorize a bulk SET (section 6.3).
2. **Firmware payloads travel verbatim.** Notification packets, meter frames,
   RTA frames and bulk blobs are relayed exactly as the device produced them.
   Clients decode them with the same code they would use over USB, and the
   firmware's own wire-format version and capability commands remain the
   only gates a client needs.
3. **A small JSON control plane for what the firmware does not know about:**
   discovery, authentication, the device inventory, subscriptions and locks.
   JSON is additive by construction; unknown fields are ignored.
4. **Thin hubs.** An ESP32 must be able to implement a hub. Nothing in the
   mandatory core needs more than a WebSocket server, a few kilobytes of
   state, and a UART.
5. **One protocol, several hub kinds.** A client cannot tell a Console hub
   from a bridge except through the capability list in `hello`.
6. **Compatible evolution.** Major version lives in the URL path. Minor
   versions add message types, fields, frame types and capability names;
   they never change the meaning of existing ones.

---

## 2. Terminology

| Term | Meaning |
|------|---------|
| Hub | The process that owns the physical link to one or more DSPi devices and serves them over the network. Kinds: `console` (Console in gateway mode, USB, and Wi-Fi for boards with a radio) and `bridge` (standalone microcontroller, UART). |
| Device link | The path a hub uses to reach one device: `usb`, `uart`, `wifi` or `ble`. The device's own Wi-Fi control service is UDP, its BLE control service carries the same messages, and neither is Link (sections 9.1.2 and 9.1.3). |
| Network controller | The one client, at most, that holds a device's wireless control at a time (the holder). Wi-Fi and BLE share that one holder. A hub with a `wifi` or `ble` link is the network controller of that device. USB, UART and I2C control are never blocked by it (sections 9.1.2 and 9.1.3). |
| Device | One DSPi board, identified by its 16-character serial (`SYS.SERIAL`, 0x0121), which is also the USB `iSerialNumber`. |
| Command ID | The 16-bit number `(page << 8) \| command` that names one firmware vendor command. The page travels in the high byte of `wIndex` and the command number in `bRequest` (section 8.2). Different pages reuse the same command numbers, so a `bRequest` alone does not name a command. |
| Legacy device | A device whose firmware predates the paged commands (1.1.6 and older). It does not answer `SYS.PROTOCOL_INFO` (section 7.4). |
| Client | Anything that connects to a hub: Console in client mode, the web UI, a mobile app, a script. |
| Session | One authenticated WebSocket connection. Has a session id, a role, and a client name. |
| Handle | A small integer (0..254) the hub assigns to a device for the lifetime of its attachment. Used in binary frames instead of the serial. 255 is reserved. |
| Command | One tunnelled vendor request and its response. |

---

## 3. Discovery

### 3.1 DNS-SD

Hubs advertise one DNS-SD (Bonjour / mDNS) service instance per hub:

```
Service type:   _dspi._tcp.local.
Instance name:  the hub's user-visible name (UTF-8, e.g. "Studio Mac" or "DSPi Bridge 3F2A")
Port:           the WebSocket/HTTP port (default 11915, decimal of the USB VID 0x2E8B)
```

TXT record keys (all values are ASCII; unknown keys must be ignored):

| Key | Required | Value |
|-----|----------|-------|
| `v` | yes | Highest protocol major version served, currently `1`. |
| `hid` | yes | Hub id: a lowercase UUID string, stable for the life of the installation. |
| `kind` | yes | `console` or `bridge`. |
| `auth` | yes | `none` or `pin`. See section 6. |
| `n` | yes | Number of devices currently shared, decimal. |
| `d` | no | Comma-separated serials of shared devices, so a client can show devices before connecting. Omit if it would push the TXT record past 400 bytes. |
| `tls` | no | `1` if the port speaks TLS (clients use `wss://` and `https://`). Absent means plaintext. |
| `path` | no | WebSocket path if not the default `/dspi/v1`. |
| `web` | no | `1` if `GET /` serves a browser UI. |

Clients that want to present *devices* rather than hubs union the `d` lists
(or the `device.list` results) across every hub they can see and key the
result on serial. A device that moves from one hub to another is the same
device; hubs are only the way to reach it.

### 3.2 HTTP info endpoint

Every hub also answers a plain HTTP request so manual-IP entry and scripts
work without DNS-SD:

```
GET /dspi/v1/info
200 OK, Content-Type: application/json
{
  "proto": {"major": 1, "minor": 3},
  "hub":   {"id": "<uuid>", "name": "Studio Mac", "kind": "console", "version": "1.1.7"},
  "auth":  "none",
  "tls":   false,
  "ws":    "/dspi/v1",
  "devices": [ {"serial": "E46058388B1A2E2C", "name": "Living room"} ]
}
```

`Access-Control-Allow-Origin: *` is set on this endpoint only, so a page
served from another hub (or from a file) can probe it.

### 3.3 Manual entry

A client must accept a bare host or `host:port` typed by the user and derive
`http://host:port/dspi/v1/info`, then the WebSocket URL from the response.
A web page can open a Link session only with the hub that served it (section
4), so for a browser this means the page's own hub; native clients may
reach any hub this way.

### 3.4 Devices on Wi-Fi

A DSPi with a radio (a Pico W or Pico 2 W build) that has Wi-Fi control
switched on advertises its own DNS-SD service, `_dspi._udp`. That service is
the device's UDP control port. It is not a hub and does not speak Link.
Clients do not browse it. They reach such a device through a hub that has
adopted it (section 9.1.2), and the device object then says `link: "wifi"`.

A device with BLE control switched on also advertises a Bluetooth LE
service. It is not a hub either. Clients do not scan for it. They reach the
device through a hub that connects to it (section 9.1.3), and the device
object then says `link: "ble"`.

The device takes wireless control from one network client at a time, over
Wi-Fi or BLE. Its TXT
record (keys in section 9.1.2) says nothing about who holds control or
whether the device is in open mode. Only the device's DISCOVER reply
carries that, and a client of a hub learns it from the device object's
`offline_reason` and `holder` (section 7.4).

---

## 4. Transport

- **WebSocket** (RFC 6455) at `ws://host:port/dspi/v1` (or `wss://` when TLS
  is advertised). Sub-protocol name `dspi-link-1` must be requested by the
  client and echoed by the hub. Hubs may refuse connections that do not
  request it.
- A browser sends an `Origin` header with every WebSocket upgrade; native
  apps send none. A hub refuses an upgrade whose `Origin` names any site
  but the hub itself (its own address or name), so a web page open in a
  browser on the hub's network cannot drive the hub through that browser.
  A hub compares the origin with names it knows are its own, not with the
  request's `Host`, which a hostile page controls through DNS rebinding.
- **Text frames carry JSON control messages** (section 7).
- **Binary frames carry data-plane frames** (section 8).
- WebSocket ping/pong is the keepalive. The hub pings every 10 s and closes a
  session that has not answered within 30 s. Clients may ping too; a client
  whose ping goes unanswered treats the connection as lost, closes it and
  reconnects.
- A single WebSocket frame carries exactly one message. Message size limit is
  advertised by the hub in `hello` (`limits.max_frame`, at least 16384 bytes).
- Connections are multiplexed: one session may address every device the hub
  shares. There is no per-device connection.

### 4.1 Why WebSocket

It is the one transport every intended client has natively: browsers, iOS
(`URLSessionWebSocketTask`, `Network.framework`), Android (OkHttp), .NET
(`ClientWebSocket`, for the Windows console), Python, and ESP-IDF's
`esp_http_server`. It gives framing, keepalive, and the HTTP upgrade path that
lets one port serve the API, the info endpoint and the web UI.

### 4.2 HTTP surface on the same port

| Path | Method | Purpose |
|------|--------|---------|
| `/dspi/v1` | WebSocket upgrade | The protocol. |
| `/dspi/v1/info` | GET | Discovery info, section 3.2. |
| `/` and static assets | GET | Optional browser UI (`web=1`). |

Nothing else is defined. There is deliberately no REST API for device
control; the WebSocket is the single place commands go, which keeps
serialisation, locking and attribution in one path.

A hub may serve paths of its own outside `/dspi/`, such as the Wi-Fi setup
endpoints a bridge offers before it has joined a network
(`esp32_bridge_spec.md`). Such paths are not part of this protocol, and they
must never carry device commands.

---

## 5. Session lifecycle

```
client                                  hub
  |---- WebSocket upgrade --------------->|
  |<--- 101 Switching Protocols ----------|
  |---- {"t":"hello", ...} -------------->|
  |<--- {"t":"hello", ...} ---------------|      (includes auth requirement)
  |---- {"t":"auth.token"|"auth.pair"} -->|      (skipped when auth is "none")
  |<--- {"t":"ok", role, session} --------|
  |---- {"t":"device.list"} ------------->|
  |<--- {"t":"ok", devices:[...]} --------|
  |     ... commands, events, polls ...   |
```

Until `auth` succeeds (or the hub reports `auth: "none"` in its hello), the
hub answers every other message with `err` code `unauthenticated` and
discards binary frames. A hub closes the socket with WebSocket close code
4001 after 30 s without a successful auth.

Close codes used by hubs:

| Code | Meaning |
|------|---------|
| 1000 | Normal close. |
| 1001 | Keepalive failure: no inbound frame for 30 s. Clients reconnect with backoff and re-read state. |
| 1011 | Client stopped reading: the connection stayed unwritable for 10 s. Clients reconnect with backoff and re-read state. |
| 1013 | Client sent faster than the hub can take its messages. Clients reconnect with backoff and re-read state. |
| 4000 | Protocol error (malformed message, unknown sub-protocol). Clients do not reconnect: the same client would fail the same way. |
| 4001 | Authentication timeout or failure limit reached. |
| 4002 | Token revoked. |
| 4003 | Hub shutting down. Clients reconnect with backoff (1 s, 2 s, 4 s, ... capped at 30 s). |

---

## 6. Authentication and authorization

### 6.1 Modes

| `auth` | Behaviour |
|--------|-----------|
| `none` | Every connection is an `admin` session: the hub opens the session as soon as it answers `hello`, and the client sends no auth message. A client that wants its session id (for echo suppression) may still send `auth.pair` with any PIN and receives the usual `ok`. If that courtesy `auth.pair` fails, the session is still open and `admin`; the client carries on without a session id and cannot suppress its own echoes. |
| `pin` | A new client pairs once with a PIN and receives a long-lived token. Afterwards it presents the token. The PIN is either generated by the hub for each pairing window or fixed by the user (section 6.2). |

Hubs default to `none`. A DSPi on a home network is a low-risk device, and
most users never need more. A hub offers `pin` where the user first sets it
up (Console's Networking settings, a bridge's setup page), and the control
that offers it starts in the off position, so a user who skips it gets
`none`. Whenever `pin` is on, the rate limits and hash-only storage of
section 6.2 are mandatory.

### 6.2 Pairing

A hub in `pin` mode takes its PIN from one of two sources, and reports which
in `hello` as `pin_source` (section 7.2):

- **`window`** (the default when `pin_source` is absent). The user opens the
  hub's pairing window, for example "Allow new client" in Console's
  Networking settings. The hub generates a 6-digit PIN, displays it, and
  accepts pairing attempts for 2 minutes. This suits hubs with a screen.
- **`fixed`**. The user chooses a 6-digit PIN when setting the hub up, and
  the hub accepts it at any time. This suits hubs without a screen, such as
  a bridge, which has nowhere to display a generated PIN.

Pairing is the same for both sources:

1. The client sends `auth.pair` with the PIN, a client name, and the role it
   requests. The hub returns a token: 32 random bytes, base64url, plus the
   granted role. The granted role may differ from the requested one; a hub
   with a fixed PIN typically grants `admin` to everyone who knows it.
2. The client stores the token against the hub id `hid` (not the address,
   which may change). Console and the mobile apps keep it in the platform
   keychain; the web UI keeps it in `localStorage` for the hub's origin.

A client words its PIN prompt from `pin_source`: "Enter the PIN shown on the
hub" for `window`, "Enter the hub's PIN" for `fixed`.

The hub records `{token hash, client name, role, created, last seen}` and
lists these in its UI so the user can rename, change the role of, or revoke
any client. A hub stores only a SHA-256 of the token. Revocation and role
changes apply to the client's live sessions at once: a revoked client's
connections are closed with code 4002, and a re-roled client's next command
is judged by the new role.

Rate limit: after 5 failed `auth.pair` or `auth.token` attempts from one
address within a minute, the hub answers `rate_limited` for 60 s. A window
PIN is invalidated after any 5 failures.

A fixed PIN is long-lived, so it follows different rules:

- It is never invalidated by failures, since that would lock out its owner.
  The per-address limit above still applies, and in addition the hub refuses
  every `auth.pair` for 60 s after 20 failures from all addresses together
  within a minute, which slows guessing spread across many addresses. That
  hub-wide limit does not apply to `auth.token`: a token cannot be guessed,
  and refusing tokens too would let anyone guessing PINs lock every paired
  client out.
- The hub stores only a salted, deliberately slow hash of it (for example
  PBKDF2-HMAC-SHA256), never the PIN itself.
- Changing the PIN, or switching the auth mode, revokes every token. Live
  sessions holding a revoked token are closed with code 4002.

### 6.3 Roles

| Role | May |
|------|-----|
| `viewer` | Issue `GET`-direction commands classed *read*, subscribe to polls, receive notifications. |
| `control` | Everything `viewer` can, plus `SET` commands classed *control* (EQ, routing, volumes, presets, DSP features, test signals, RTA). |
| `admin` | Everything, including *config* (pins, input sources, control interfaces, control surfaces, every other device setting, saving and erasing them, bootloader entry, firmware install, hub settings, client management). |

The hub classifies each command, by its command ID and direction, into
*read*, *control* or *config* with a table it owns and maintains. The hub
takes the command ID from the CMD frame as `(wIndex & 0xFF00) | bRequest`
(section 8.2); it never classifies by `bRequest` alone. Because the table is
hub policy, the hub publishes the session's effective denial list in the auth
`ok` reply (`policy.denied_ids`, an array of `[id, dir]` pairs with `dir` 0
for SET and 1 for GET as in a CMD frame, section 7.3) so clients can grey out
controls without guessing. In `auth: none` mode there is no auth exchange
unless the client chooses to send `auth.pair` (section 6.1), so a client
receives the list only if it does. A command outside the role gets status
`0x81 DENIED`.

Every GET is *read*: in firmware 1.1.7 a GET never changes device state. The
only side effect any GET has is that a read of analyser bands or bins keeps
the analyser running (section 7.15). The class of a SET is what the change
does, not which flags the firmware gives the command: a flash write is not
*config* by that fact alone, and preset save, load, delete, undo and naming,
the sound reset, the device and input source names, the input source and the
bulk SET without its device flag are *control*.

**A bulk SET with the device flag is *config*.** The bulk block holds the
sound and also the wiring and other device settings. The device applies the
second part only when bit 0 of the block's header flags, the byte at offset
12, is set. A hub therefore reads that one bit before it classes the SET.

- For `STORE.ALL_PARAMS` (0x0240) the byte is `payload[12]`.
- For `STORE.ALL_PARAMS_CHUNK` (0x0241) `wValue` is the chunk's offset in the
  block, so the byte is `payload[12 - wValue]` when
  `wValue <= 12 < wValue + wLength`. This holds however the header is split
  over chunks.
- With the bit set the SET is *config*. With it clear, or when the payload
  does not hold that byte, the SET keeps the class in the table, *control*.

This is the only part of a command payload a hub looks at. A bulk GET always
reports the flag as 0, so writing back a block that was read changes no
device setting. `policy.denied_ids` cannot express the rule: it leaves both
commands out for a `control` session, whose client must expect
`0x81 DENIED` for a SET with the flag on.

**One *control* command can still change the wiring.** A preset may be saved
with its own wiring, which `STORE.PRESET_LOAD` (0x0211) then applies. Only an
admin can turn that on, because `STORE.PRESET_RECALL` (0x0218) is *config*.
Any other preset leaves the wiring alone.

A command with both directions has one class per direction, and the two
usually differ: `DYN.LIMITER_THRESHOLD` (0x0711) is *control* to set and
*read* to get, and `OUTPUT.LATENCY` (0x0420), a device setting that restarts
the outputs muted, is *config* to set. Section 9.3 gives the table encoding.

### 6.4 Transport security

Hubs serve plaintext by default because browsers cannot be made
to trust a self-signed certificate on a LAN without user friction, and the
threat model is "devices on my own network". Hubs may offer TLS (`tls=1`);
native clients pin the certificate on first use (trust on first use, keyed by
`hid`) and warn if it changes. Tokens are only ever sent inside the WebSocket
after `hello`, never in URLs. Without TLS, a PIN typed into a client also
crosses the network in plaintext; the threat model accepts this.

Hubs must bind to LAN interfaces only and must never be exposed through
router port forwarding. Remote access is out of scope; a VPN such as
Tailscale or WireGuard is the recommended route and needs no protocol
support.

---

## 7. Control plane (JSON, text frames)

### 7.1 Envelope

Every text frame is one JSON object with a string `t` (type). Requests carry
an integer `id` chosen by the sender (unique per session while outstanding).
Replies echo `id` and have `t` equal to `ok` or `err`. Events have no `id`.

```json
{"t": "device.list", "id": 7}
{"t": "ok", "id": 7, "devices": [ ... ]}
{"t": "err", "id": 7, "code": "denied", "msg": "admin role required"}
```

JSON keys are `snake_case` throughout (`max_frame`, `wire_version`,
`locked_by`). Implementations must not depend on key order. Timestamps are
ISO-8601 UTC with a `Z` suffix. Binary blobs inside JSON are standard base64
with padding, in fields whose names end in `_b64`.

Error codes: `unauthenticated`, `denied`, `bad_request`, `unknown_type`,
`no_device`, `locked`, `busy`, `rate_limited`, `unsupported`, `internal`.
A hub answers an unknown request type with `err` `unknown_type`; a client
ignores unknown event types. Both ignore unknown fields.

### 7.2 hello

Client to hub, first message:

```json
{"t": "hello", "proto": {"major": 1, "minor": 3},
 "client": {"name": "Living Room iPad", "app": "DSPi Mobile", "version": "0.1"}}
```

Hub to client, in reply (no `id`):

```json
{"t": "hello",
 "proto": {"major": 1, "minor": 3},
 "hub": {"id": "<uuid>", "name": "Studio Mac", "kind": "console", "version": "1.1.7"},
 "auth": "pin", "pin_source": "window",
 "caps": ["cmd", "notify", "poll", "snapshot", "lock", "fw_install", "web", "rename"],
 "limits": {"max_frame": 65536, "max_payload": 8192, "max_inflight": 8,
            "poll_max_hz": 20, "poll_budget_bps": 200000}}
```

`caps` lists what the hub implements beyond the mandatory core:

| Capability | Meaning |
|------------|---------|
| `cmd` | Command tunnel (mandatory). |
| `notify` | Notification relay (mandatory when the link to the device can deliver notifications; a bridge whose UART has `notify_enable` off omits it and clients fall back to polling). |
| `poll` | Poll subscriptions (mandatory). |
| `snapshot` | `device.snapshot` served from the hub's cache. |
| `lock` | Exclusive device locks. |
| `fw_install` | Firmware installation through the hub (Console hubs only; a bridge cannot reach the UF2 bootloader). |
| `web` | Browser UI on `/`. |
| `rename` | Device names (`device.rename`), stored on the board where its firmware supports it (section 7.4). |
| `hub_config` | Hub settings messages, section 7.10. Added in 1.2. |
| `wifi` | Wi-Fi scan and join, section 7.11, for hubs that manage their own network connection. Added in 1.2. |
| `auth_config` | Changing the auth mode and fixed PIN remotely, section 7.12. Added in 1.2. |
| `reset` | Hub restart and reset, section 7.13. Added in 1.2. |
| `hub_update` | Updating the hub's own firmware, section 7.14. Added in 1.2. |

`pin_source` is `window` or `fixed` (section 6.2) and is present only when
`auth` is `pin`. A client treats a missing `pin_source` as `window`. Added in
1.2.

`limits.max_payload` is the largest command payload (either direction) the
hub accepts, at least 8192 so the bulk blob fits. `poll_budget_bps` is the
most poll bandwidth the hub grants a session; a bridge on a 115200-baud UART
advertises a small one. A hub may share it among all sessions, so a session
can be granted less while others poll.

### 7.3 Authentication messages

```json
{"t": "auth.token", "id": 1, "token": "<base64url>"}
{"t": "ok", "id": 1, "session": 12, "role": "control",
 "policy": {"denied": [], "denied_ids": [[304,0],[561,0]]}}

{"t": "auth.pair", "id": 1, "pin": "482913", "name": "Living Room iPad", "role": "control"}
{"t": "ok", "id": 1, "session": 12, "role": "control", "token": "<base64url>", "policy": {...}}

{"t": "auth.list", "id": 2}                         (admin)
{"t": "ok", "id": 2, "clients": [{"cid": 3, "name": "Living Room iPad", "role": "control",
                                  "created": "2026-09-08T10:12:00Z", "last_seen": "...", "online": true}]}
{"t": "auth.revoke", "id": 3, "cid": 3}             (admin)
{"t": "auth.set_role", "id": 4, "cid": 3, "role": "viewer"}   (admin)
```

`session` is the session id the hub stamps into notification frames as
`origin` (section 8.3). A client must remember it.

`policy.denied_ids` lists the commands the session's role may not send, as
`[id, dir]` pairs (section 6.3). The example denies `SYS.ENTER_BOOTLOADER`
(0x0130) and `STORE.ERASE` (0x0231), both SETs. A real list is longer.
`policy.denied` is the 1.2 field, which held `[bRequest, dir]` pairs; a 1.3
hub always sends it empty, because a `bRequest` cannot name a paged command,
so a 1.2 client greys out nothing and the hub still enforces the role. Added
in 1.3.

### 7.4 Device inventory

```json
{"t": "device.list", "id": 5}
{"t": "ok", "id": 5, "devices": [
  {"handle": 0, "serial": "E46058388B1A2E2C", "name": "Living room",
   "platform": 1, "fw": "1.1.7", "fw_beta": 0, "outputs": 8, "inputs": 8,
   "protocol": {"major": 1, "minor": 0},
   "wire_version": 42, "state": "online", "link": "usb",
   "locked_by": null}
]}
```

| Field | Source |
|-------|--------|
| `handle` | Hub-assigned, section 2. Stable until `device.removed`. |
| `serial` | `SYS.SERIAL` (0x0121). |
| `name` | The board's own name (`SYS.DEVICE_NAME` 0x0124) when it is set. Otherwise the hub-stored name, and failing that a default derived from the serial. The hub applies this order each time the device comes online. |
| `platform`, `fw`, `outputs` | `SYS.PLATFORM` (0x0120), 7-byte read with the same layout as the 1.1.6 `REQ_GET_PLATFORM` reply. `fw` is `major.minor.patch` from bytes 1, 4 and 5, or from the byte 2 nibbles on legacy firmware that returns only 4 bytes. |
| `fw_beta` | Byte 6 of the same read: the beta number, 0 for a final release. Betas of one patch share its `fw` string, so this is the only field that tells them apart. A build made between two betas still reports the earlier one, so a client never gates a feature on it (section 10). A hub omits it when the device returns fewer than 7 bytes, and a client treats a missing field as unknown, not as 0. Added in 1.1. |
| `protocol` | The device's vendor protocol version, `major` and `minor` from bytes 4 and 5 of `SYS.PROTOCOL_INFO` (0x0110). Absent for a legacy device. Added in 1.3. |
| `inputs` | Compile-time input count if the hub knows it; else omitted. A client that needs the channel layout and finds `inputs` missing reads it from the bulk header (`STORE.ALL_PARAMS`). |
| `wire_version` | From the bulk header, if the hub has read it; else omitted. Clients must still read it themselves. |
| `state` | `online`, `offline` (known device currently unplugged; handle retained for 60 s), `updating` (firmware install in progress). A `wifi` or `ble` device held by another network controller stays listed `offline` for as long as the hub can still see it (section 9.1.2). |
| `link` | `usb`, `uart`, `wifi` or `ble`: the path the hub uses to reach the device now. Tells a client what to expect for latency and bulk timing, and over `wifi` and `ble` that a few commands are refused (sections 9.1.2 and 9.1.3). A device the hub can reach over several links is one device object on one link at a time, chosen by the hub, and `device.changed` reports a change of `link` (section 9.1.4). `wifi` and `ble` added in 1.3. |
| `offline_reason` | Why the device is `offline`, when the hub knows: `in_use` (another network controller holds the device), `taken` (another network controller took control from this hub), `auth` (the device refused the hub's token), `disabled` (the device's Wi-Fi or BLE control is off) or `unreachable` (no answer). Present only while `state` is `offline`. A client shows an unknown value as a plain offline. Only a `wifi` or `ble` device carries it in this version (sections 9.1.2 and 9.1.3). Added in 1.3. |
| `holder` | With `offline_reason` `in_use` or `taken`: who holds the device's control, as `{"name": "<display name>", "id": "<16 hex digits>"}`. `id` is absent when the holder is anonymous, and `holder` is `null` once the device is free. A hub's `id` is the first 16 hex digits of its `hid` with the dashes removed, so a client can find the hub that holds the device (section 9.1.2). Added in 1.3. |
| `locked_by` | Session id holding an exclusive lock, or `null`. |

A `wifi` device that another hub took control of, as a client sees it:

```json
{"handle": 1, "serial": "0123456789ABCDEF", "name": "Rack", "platform": 0,
 "fw": "1.1.7", "fw_beta": 3, "state": "offline", "link": "wifi",
 "offline_reason": "taken",
 "holder": {"name": "Studio Mac", "id": "0f1e2d3c4b5a6978"}, "locked_by": null}
```

**Identifying the firmware generation.** The first request a hub sends a
device is a GET of `SYS.PROTOCOL_INFO` (0x0110, 16 bytes). A reply that
starts with the ASCII bytes `DSPi` comes from paged firmware; byte 4 is the
protocol major, which must be 1, and the hub fills `protocol` from it. A USB
STALL, or UART status `0x02`, means a legacy device. The probe is safe on
both generations. It must come first because legacy firmware ignores the page
byte and would run whichever 1.1.6 opcode shares the command number of a
paged request, and several of those numbers belong to factory reset and
preset writes.

**Legacy devices.** A 1.3 hub sends a legacy device nothing paged and
forwards nothing to it: it answers every CMD for that handle with
`0x86 UNSUPPORTED` and every `poll.subscribe` with `err` `unsupported`. It
may still list the device (with `fw` from the legacy `REQ_GET_PLATFORM`,
0x7F) so that a client can offer a firmware update, and `fw.install` works on
it (section 7.8). A hub that cannot install firmware, such as a bridge, need
not list it at all. A client sends paged commands, and subscribes polls,
only to a device whose object carries `protocol` with `major` 1; a later
major may change what a command means.

Events, sent to every session:

```json
{"t": "device.added",   "device": { ...same object... }}
{"t": "device.removed", "handle": 0, "serial": "..."}
{"t": "device.changed", "device": { ...same object... }}
```

`device.rename {handle, name}` (control or admin) renames the device. The
hub writes the `SYS.DEVICE_NAME` SET (0x0124) as the requesting session,
replies `ok` once the board accepts the write, and emits `device.changed`
when the board's `NOTIFY_EVT_DEVICE_NAME` (0x10) arrives. That notification
is the only thing that sets the name of such a board, so a rename from any
source is seen, including a raw `SYS.DEVICE_NAME` SET through `cmd`. The hub
reduces the name to what the board can store: printable ASCII, gaps left by
dropped characters closed, ends trimmed, at most 31 characters. An empty
name clears it. Like a `cmd`, the write honours locks and the session's
in-flight limit: while another session holds the device's lock (section 7.7)
the rename answers `locked`, and past the limit it answers `busy`. A board that is not attached, or an
unknown handle, answers `no_device`. For a legacy device that a hub lists,
the hub changes its stored name and emits `device.changed` itself. Names stored on the board
travel with it, so it keeps its name on any hub or computer. The new name
shows at once, and the board stores it a little later with its other
settings (section 7.16).

A hub that holds a stored name for a board reporting an empty
name writes the stored name to the board once at attach. It deletes its
stored entry when the board accepts that write, when it reads a non-empty
board name, and on any `NOTIFY_EVT_DEVICE_NAME` for that board, so a later
clear is never undone. The full rules are in the firmware repo's
`Documentation/Features/device_name_spec.md`.

### 7.5 Snapshot

```json
{"t": "device.snapshot", "id": 6, "handle": 0}
{"t": "ok", "id": 6, "handle": 0, "wire_version": 42, "age_ms": 120,
 "bulk_b64": "<STORE.ALL_PARAMS blob, base64>", "status_b64": "<MEAS.LEVELS response>"}
```

The hub keeps one cached bulk blob per device, refreshed on
`BULK_INVALIDATED` and patched in place from every `PARAM_CHANGED` it
relays, so a client's first screen costs one round trip instead of a
bulk transfer plus dozens of GETs. `age_ms` says how stale the cache is.
Instead of patching, a hub may mark the cache stale on every `PARAM_CHANGED`
and re-read the blob when the next snapshot is requested, which keeps it from
having to interpret parameter payloads. Clients cannot tell the two apart
except through `age_ms`. A hub that does not implement the cache omits the
`snapshot` capability and clients read the device directly.

### 7.6 Poll subscriptions

Meters, RTA frames and any other transient state are not notified by the
firmware; they must be polled. Rather than defining a meter format that would
need updating every time the firmware adds one, a session tells the hub which
`GET` commands to poll and how often, and the hub pushes the verbatim
responses as binary `POLL` frames (section 8.4). Identical polls requested by
several sessions are executed once and fanned out.

```json
{"t": "poll.subscribe", "id": 8, "handle": 0, "polls": [
  {"slot": 0, "req": 16,  "val": 0, "idx": 2306, "len": 39, "hz": 10},
  {"slot": 1, "req": 35,  "val": 3, "idx": 2306, "len": 82, "hz": 15}
]}
{"t": "ok", "id": 8, "granted": [{"slot": 0, "hz": 10}, {"slot": 1, "hz": 12}]}

{"t": "poll.unsubscribe", "id": 9, "handle": 0, "slots": [1]}
```

`req`, `val`, `idx` and `len` are the `bRequest`, `wValue`, `wIndex` and
`wLength` of the GET, exactly as in a CMD frame (section 8.2), so `idx`
carries the page: slot 0 polls `MEAS.LEVELS` (0x0910, `idx` 0x0902) and slot
1 polls `MEAS.RTA_BANDS` (0x0923) for analyser channel 3. `len` must not be 0
and must fit the device: the levels frame above is `2 * channels + 7` bytes,
39 on a 16-channel RP2350 and 19 on a 6-channel RP2040, so a client reads the
channel count from the bulk header first. `slot` is a session-chosen number 0..15 that comes back
in each `POLL` frame.
The hub may grant a lower rate than requested to stay inside
`poll_budget_bps`; it reports the granted rates. A hub that cannot grant a
useful rate (the bridge's floor is 1 Hz) answers `busy` and leaves the
session's polls as they were. Poll commands must be GETs, which are all
classed *read*. A subscription ends when the session closes, when the device
goes offline, or on `poll.unsubscribe`. A client that still wants a feed
subscribes again when the device comes back online. A `poll.subscribe` for a
slot the session already uses replaces that slot's poll. Hubs must stop
polling a device the moment no session subscribes, since RTA and some meters
switch themselves off when unread and keeping them alive costs device CPU.

### 7.7 Locks

Long operations that must not be interleaved with other clients' commands
(firmware install, the `STORE.ALL_PARAMS` SET, preset save with its flash blackout)
take an exclusive lock:

```json
{"t": "lock.acquire", "id": 10, "handle": 0, "reason": "Applying configuration", "timeout_ms": 10000}
{"t": "ok", "id": 10}
{"t": "lock.release", "id": 11, "handle": 0}
```

While locked, commands from other sessions get status `0x85 LOCKED` and
`device.changed` carries `locked_by`. The hub releases a lock when its
session closes or the timeout elapses. A hub caps `timeout_ms` at 60000 and
reports the value it granted as `timeout_ms` in the `ok`, answers a negative
one with `bad_request`, and refuses `lock.acquire` from a viewer with
`denied`, since a viewer cannot write. A hub without the `lock` capability
serialises commands as usual and clients skip the lock step.

DSPi Console takes the lock for these flows, on its own hub as session 1 and
on a remote hub through `lock.acquire`, and releases it on every exit:

| Flow | `reason` | `timeout_ms` |
|------|----------|--------------|
| Configuration import (`.dspipreset` apply) | `Applying configuration` | 60000 |
| Preset save (`STORE.PRESET_SAVE`) | `Saving preset` | 5000 |
| Preset copy (two saves and the wait between them) | `Copying preset` | 10000 |
| Preset undo (`STORE.PRESET_UNDO`) | `Undoing a preset change` | 5000 |
| Flash save (a `STORE.PRESET_SAVE` to the active slot; firmware 1.1.7 has no separate flash save) | `Saving to flash` | 5000 |
| Device backup to a file, renewed between steps | `Backing up the device` | 60000 |
| Restore from a backup file, renewed between steps | `Restoring a backup` | 60000 |
| IR learn, from arm until the result, cancel or timeout | `Learning an IR code` | 15000 |
| Firmware install, from before `SYS.ENTER_BOOTLOADER` until the install ends | `Installing firmware` | 60000 |

If the lock is refused the flow sends nothing and says "Another console is
applying changes". The backup and restore flows also hold off saving on the
device while they run (section 7.16). The same wording appears briefly in the
status row when an ordinary command is answered `0x85 LOCKED`. The Console's
configuration import applies its document as individual commands, not the
`STORE.ALL_PARAMS` SET. A firmware install's lock normally ends with the
device: the reboot detaches it from the hub.

### 7.8 Firmware install (Console hubs)

```json
{"t": "fw.install", "id": 12, "handle": 0, "size": 393216, "sha256": "<hex>", "version": "1.1.8"}
{"t": "ok", "id": 12, "xfer": 3}
   ... client sends FWDATA binary frames with xfer 3 (section 8.5) ...
{"t": "fw.progress", "handle": 0, "phase": "uploading"|"rebooting"|"copying"|"verifying", "pct": 42}
{"t": "fw.done", "handle": 0, "ok": true, "fw": "1.1.8", "fw_beta": 0}
```

Requires `admin` and implicitly takes the lock. The hub validates the SHA-256
before touching the device, enters the bootloader (`SYS.ENTER_BOOTLOADER`,
0x0130, a zero-length SET; `REQ_ENTER_BOOTLOADER` 0xF0 on a legacy device),
copies the UF2 and waits for the device to re-enumerate with the expected
version. The device first stores any settings it has not saved yet, so it can
take up to about 1 s longer to leave. The device is `updating` throughout and
`device.changed` fires at each state.

A hub answers `fw.install` for a device whose `link` is `wifi` or `ble` with
`err` `unsupported`, because the firmware refuses bootloader entry over Wi-Fi
and BLE (sections 9.1.2 and 9.1.3). The user connects the board over USB
first.

`version` is the release tag without its `v`: `1.1.8` for a final release,
`1.1.8-beta2` for a beta. Two betas of one patch report the same `fw`, so
when the device returns the 7-byte platform reply the hub also compares
`fw_beta` (section 7.4) with the beta in `version`, `-beta<n>` or 0 when
absent. Firmware that returns 6 bytes or fewer cannot report a beta; the hub
then compares `fw` alone. A 1.0 hub compares `fw` only and does not expect a
suffix, so a client sends a minor-0 hub `major.minor.patch` without one.

### 7.9 Hub management (admin)

```json
{"t": "hub.stats", "id": 13}
{"t": "ok", "id": 13, "sessions": 3, "uptime_s": 8812,
 "devices": [{"handle": 0, "cmds": 18233, "errors": 2, "avg_rtt_ms": 1.4, "notify_dropped": 0}]}
{"t": "hub.rename", "id": 14, "name": "Studio Mac"}
```

A hub may add fields of its own to the `hub.stats` reply; the bridge's are
listed in `esp32_bridge_spec.md`.

Sections 7.10 to 7.14 let a client administer the hub itself, so that a hub
without a screen (a bridge) can be configured from its own web page or from
Console without a protocol of its own. Each group has its own capability,
because a Console hub needs few of them. Every message in these sections
requires `admin`; in `auth: none` mode every session is `admin`.

### 7.10 Hub settings (`hub_config`)

```json
{"t": "hub.config.get", "id": 20}
{"t": "ok", "id": 20,
 "config":  {"name": "DSPi Bridge 3F2A", "uart": {"tx_pin": 19, "rx_pin": 18, "baud": 1000000}},
 "options": {"uart": {"tx_pin": [4, 13, 18, 19, 21], "rx_pin": [4, 13, 18, 19, 21, 34]}}}

{"t": "hub.config.set", "id": 21, "config": {"uart": {"baud": 921600}}}
{"t": "ok", "id": 21, "config": { "...": "the whole configuration after the change" }}

{"t": "hub.config.changed", "config": { "...": "the whole configuration" }}
```

- `config` is a JSON object whose keys are defined by the hub kind. This
  document defines only `name`, the hub's user-visible name, which is the
  same value `hub.rename` sets. The bridge's keys are in
  `esp32_bridge_spec.md`.
- `options` is optional. For a key whose values come from a fixed set, it
  holds the permitted values in the same position in the object, so a client
  can offer a choice without knowing the hub's hardware.
- `hub.config.set` carries only the keys being changed. Nested objects merge;
  any other value replaces the old one. The hub validates the result as a
  whole and applies all of it or none of it. On failure it answers
  `bad_request` with a `field` member naming the offending key as a dotted
  path (`"uart.tx_pin"`) and changes nothing.
- Unlike message fields, configuration keys are data: an unknown key in
  `hub.config.set` is an error (`bad_request`), so a typo is never silently
  ignored.
- Secrets never appear in `config`. Wi-Fi credentials and the PIN have their
  own write-only messages (sections 7.11 and 7.12).
- After a successful change, the hub sends `hub.config.changed` to every
  `admin` session, including the one that made the change.

### 7.11 Wi-Fi (`wifi`)

For hubs that manage their own network connection.

```json
{"t": "hub.wifi.scan", "id": 22}
{"t": "ok", "id": 22,
 "current":  {"ssid": "Home", "rssi": -50, "ip": "192.168.1.40"},
 "networks": [{"ssid": "Home", "rssi": -52, "secure": true},
              {"ssid": "Studio", "rssi": -71, "secure": true}]}

{"t": "hub.wifi.join", "id": 23, "ssid": "Studio", "password": "<passphrase>"}
{"t": "ok", "id": 23}
```

A scan takes a few seconds; the hub answers within 10 s. `networks` is sorted
strongest first and lists each SSID once. `password` is an empty string for an
open network.

`ok` to `hub.wifi.join` means the request was accepted, not that the join
worked. The hub then closes every session with code 4003 and tries the new
network for up to 30 s. If the join succeeds, the hub keeps the new
credentials. If it fails, the hub returns to the previous network with the
previous credentials. Either way, clients find the hub again through DNS-SD
by its `hid`.

### 7.12 Authentication settings (`auth_config`)

```json
{"t": "hub.auth.set", "id": 24, "mode": "pin", "pin": "482913"}
{"t": "ok", "id": 24, "token": "<base64url>"}

{"t": "hub.auth.set", "id": 25, "mode": "none"}
{"t": "ok", "id": 25}
```

- `mode` is `none` or `pin`. With `pin`, a `pin` field of exactly six digits
  sets a fixed PIN; leaving it out selects window PINs. A hub that supports
  only one PIN source answers `unsupported` for the other.
- Every change revokes every token (section 6.2).
- When the new mode is `pin`, the hub closes every other session with code
  4002, and those clients pair again. The requesting session stays open and
  its `ok` carries a fresh token, so the client that set the PIN stays
  paired.
- When the new mode is `none`, every session stays open and is now `admin`.
- The hub updates its TXT record (section 3.1) and info endpoint at once.

### 7.13 Restart and reset (`reset`)

```json
{"t": "hub.restart", "id": 26}
{"t": "hub.reset", "id": 27, "level": "factory"}
{"t": "ok", "id": 27}
```

After answering `ok`, the hub closes every session with code 4003 and
restarts. `hub.reset` erases state first, at one of two levels:

| `level` | Erases |
|---------|--------|
| `network` | The saved network connection only. Valid only for a hub with the `wifi` capability, which comes back in its own setup mode. Everything else is kept. |
| `factory` | All hub state: settings, auth mode, PIN, tokens, device names and network connection. The hub generates a new `hid`, because it is now a new installation. |

### 7.14 Hub firmware update (`hub_update`)

```json
{"t": "hub.update", "id": 28, "size": 1376256, "sha256": "<hex>", "version": "1.0.1"}
{"t": "ok", "id": 28, "xfer": 5}
   ... client sends FWDATA binary frames with xfer 5 (section 8.5) ...
{"t": "hub.update.done", "ok": true, "version": "1.0.1"}
```

This updates the hub's own firmware, not a device's (that is `fw.install`,
section 7.8). One update runs at a time; a second request gets `busy`.

The hub checks that `size` fits before answering `ok`, and checks the SHA-256
and its own image rules (for example, that the image was built for its chip)
once the last byte lands. It sends `hub.update.done` to the requesting
session. On success, it then closes every session with code 4003 and
restarts into the new firmware. On failure, `ok` is false, a `msg` says why,
and the hub keeps running its current firmware.

A hub must keep its previous firmware and return to it if the new firmware
fails to start. A client confirms the outcome from `hub.version` in the
`hello` it receives after reconnecting.

### 7.15 Analyser sharing

The spectrum analyser (the `MEAS.RTA_*` commands, 0x0920 to 0x092A) is one engine with one
configuration shared by every session, and the firmware cannot tell sessions
apart. The host-side rules (last chooser drives, followers adopt the device's
configuration, a user action takes control) are in the firmware's
`spectrum_analyser_spec.md` section 7 and apply to every client. A hub adds
two things, because only the hub sees every session.

**Watching.** A session is watching the analyser while it has read bands or
bins (the GETs the registry flags `KEEPALIVE`: `MEAS.RTA_BANDS` 0x0923,
`MEAS.RTA_BINS` 0x0924 and `MEAS.RTA_BANDS_ALL` 0x0926) or sent
`MEAS.RTA_START` (0x0928) within the last 5000 ms, the firmware's own idle
timeout, or while it holds a poll subscription for one of those commands. A
session that closes stops watching at once. The hub recognises these
commands by their full command ID, never by `bRequest` alone.

**STOP is per session.** `MEAS.RTA_STOP` (0x0929, a zero-length SET) means
"this session has stopped watching". The hub forwards it to the device only
when no other session is watching. Otherwise it answers the session `OK` with
no payload, as the device would have, and does not touch the device.
`MEAS.RTA_START` and `MEAS.RTA_RESET` (0x092A) are always forwarded. A hub
must never forward a STOP on a session's behalf when that session closes: the
firmware stops itself 5 s after the last read.

**The configuration event is attributed.** `NOTIFY_EVT_RTA_CONFIG` (0x0D,
notification spec section 3.9) is a host-sourced event when its source byte,
at offset 16, is `HOST_SET`, `BULK_SET`, (over a bridge) `UART`, (over a
`wifi` link) `UDP` or (over a `ble` link) `BLE`, and the hub
attributes it to the session whose `MEAS.RTA_CONFIG` SET it answers, exactly as
it attributes `PARAM_CHANGED` (section 8.3). That attribution is how a client
tells its own echo from another session's change. A hub relays the packet
verbatim like every other notification.

**Viewers.** The `MEAS.RTA_CONFIG` SET, `MEAS.RTA_START`, `MEAS.RTA_STOP` and
`MEAS.RTA_RESET` are classed *control*, so a viewer can watch whatever configuration the device holds (band
reads auto-start the analyser) but cannot choose channels. Letting viewers
take part is a possible later relaxation and would need the same per-session
rules above.

### 7.16 Saving and presets

*Added in 1.3. Last updated: 2026-12-24 (firmware `61fb265`).*

This section is what a hub or client needs to know about how the device
stores things. It describes firmware with the STORE page at revision 3
(section 10). The firmware's `commands.md` section 7 gives the byte layouts,
and its `persistence_redesign_spec.md` gives the reasons.

**Device settings save themselves.** Wiring, pins, device and input names,
the output limiter and latency, the control interfaces and Control Surfaces
belong to the device. The device stores a change by itself, 3 s after the
last one unless it is set otherwise. `STORE.SAVE_POLICY` (0x0220) changes that
wait, or makes the device wait until the audio is silent. The volumes, the
selected input and the output limiter always wait for silence. No client
sends a save command after a change. A save while audio plays makes a short
dip in it, whichever client caused the save.

**What is waiting.** `STORE.SAVE_STATE` (0x0221, 16 bytes) says whether a
change waits to be stored, whether saving is held, and whether the last
write failed. It also says whether the device went back to older settings
after a crash. `NOTIFY_EVT_SAVE_STATE` (0x18) arrives when those flags
change. `STORE.SAVE_NOW` (0x0222) saves without waiting.

**Holding saves.** `STORE.SAVE_HOLD` (0x0223, 1 byte) lets a client try
device settings before keeping them, or restore many of them as one step.

| Value | Effect |
|-------|--------|
| 1 | Starts a hold, or extends the one that runs. Nothing is stored meanwhile, except a preset save. |
| 0 | Ends the hold and saves. |
| 2 | Ends the hold and puts the stored device settings back. |

- **An abandoned hold is a discard.** It ends by itself 10 s after the last
  value 1, with the effect of value 2. A client repeats 1 about every 3 s
  for as long as it needs the hold.
- **The hold belongs to the device, not to a session.** Value 2 puts back
  every client's unsaved device settings. A client takes the device lock
  (section 7.7) before it starts a hold and keeps it until the hold ends.
- A discard leaves the sound alone, and also the values the device remembers
  as they change, which are the active preset, the volumes, the selected input
  and the auxiliary outputs. It restarts the outputs muted. It sends
  `NOTIFY_EVT_INPUT_SOURCE_NAME` (0x0F) or `NOTIFY_EVT_DEVICE_NAME` (0x10)
  for each name it puts back, then `BULK_INVALIDATED`. The hold flag (0x0010) in `STORE.SAVE_STATE` clears once
  it is done.
- A discard can also put the stored UART settings back. If a host turned the
  UART on during the hold, a bridge loses the device.
- `STORE.SAVE_NOW` answers `0x18 VC_ERR_STATE` during a hold.

**Temporary changes.** A change to a device setting is stored when it comes
from a host over any link. One made with a physical control is stored only for
the remembered values, and one made by an automation never is.
`STORE.TEMPORARY` (0x0224) lists the limiter, latency, LG Sound Sync and
automation settings that differ from the stored ones for this reason. Its SET
keeps them (1) or puts them back (2).

**Presets change only when asked.** The sound is stored by
`STORE.PRESET_SAVE` (0x0210) and nothing else. `STORE.PRESET_UNDO` (0x0217)
takes back the last save or delete, one step, and answers
`0x18 VC_ERR_STATE` when there is nothing to take back.
`STORE.RESET_SOUND` (0x0230) returns the live sound to its defaults and
stores nothing.

**`OK` means accepted, not finished.** The device runs preset saves, loads,
deletes and undos, and sound resets, in the order they arrive. Up to 14 can
wait, and the next answers `0x17 VC_ERR_BUSY`. While a preset save waits, a
bulk transfer is refused with `0x04 BULK_LOCKED` or `0x17 VC_ERR_BUSY`, and
the client retries it. A client learns the result as follows.

| Command | What tells the client it is done |
|---------|----------------------------------|
| `STORE.PRESET_LOAD` | `PRESET_LOADED` (0x04), then `BULK_INVALIDATED` (0x03) |
| `STORE.RESET_SOUND` | `BULK_INVALIDATED` |
| `STORE.PRESET_DELETE`, `STORE.PRESET_UNDO` | A read of `STORE.DIRECTORY` (0x0215) or `STORE.PRESET_UNDO`. For the active preset also `BULK_INVALIDATED`. |
| `STORE.PRESET_SAVE` | No event of its own. The save count in `STORE.SAVE_STATE` goes up, or its flag 0x0020 reports a failed write. |
| `STORE.SAVE_NOW`, `STORE.SAVE_HOLD` | `NOTIFY_EVT_SAVE_STATE`, or a read of `STORE.SAVE_STATE` |

**Erasing.** `STORE.ERASE` (0x0231) empties the presets, the device settings
or the wireless settings and then restarts the board. It is USB only. A hub
sees the device leave and return, as after any restart. Erasing the device
settings turns the UART off again, so a bridge does not find the device until
someone sets it up over USB (section 9.2).

---

## 8. Data plane (binary frames)

All binary frames begin with a 4-byte header. Multi-byte integers are
little-endian, matching the firmware.

```
Offset  Size  Field   Meaning
0       1     type    Frame type, table below
1       1     flags   Reserved, 0. Receivers ignore unknown bits.
2       2     tag     Per-type meaning: request id, sequence, or transfer id
```

| Type | Direction | Name | Section |
|------|-----------|------|---------|
| 0x01 | client to hub | CMD request | 8.2 |
| 0x81 | hub to client | CMD response | 8.2 |
| 0x02 | hub to client | NOTIFY | 8.3 |
| 0x03 | hub to client | POLL | 8.4 |
| 0x04 | client to hub | FWDATA chunk | 8.5 |
| 0x84 | hub to client | FWDATA ack | 8.5 |
| 0x05 | hub to client | RESYNC | 8.6 |

Types 0x06..0x7F are reserved for future client-to-hub or bidirectional
frames; 0x85..0xFF for future hub-to-client frames. A receiver ignores frame
types it does not know; a hub answers an unknown *request* type with a CMD
response carrying status `0x86 UNSUPPORTED` and the same `tag` when it can
tell the frame was a request (types below 0x80 from a client).

### 8.1 Status codes

Byte 0 of a CMD response. Codes 0x00..0x7F are the firmware's: 0x00..0x0A
are its transport statuses and 0x10..0x1A its command result codes
(`VC_*`, firmware `commands.md`). A bridge forwards the UART status untouched
and a Console hub maps its USB result onto the same table (section 9.1). Over
Wi-Fi the hub forwards the status too, except 0x08, 0x09 and 0x0A, which
concern the hub's own access to the device and never reach a client: the
hub answers `0x80 NO_DEVICE` instead (section 9.1.2).
Codes from 0x80 are Link-level. A client shows an unknown code in hex and
treats it as a final refusal.

| Code | Name | Meaning / client action |
|------|------|-------------------------|
| 0x00 | OK | On GET, payload follows. On SET, dispatched (as with USB and UART, this does not certify the value was applied; read back if it matters). |
| 0x01 | BUSY | Device could not take the request now. Retry. |
| 0x02 | ERROR | Refused, reason unknown. Firmware 1.1.7 never sends it; a USB hub sends it for a STALL it cannot explain (section 9.1), and a legacy device sends it for any refusal. |
| 0x03 | BLOCKED | Legacy firmware only: a USB-only command refused on the UART. Firmware 1.1.7 answers `0x16` instead. |
| 0x04 | BULK_LOCKED | Bulk buffer owned by another transport, or a bulk apply pending. Retry. |
| 0x05 | CRC_ERROR | The device received a damaged frame from the hub and did not run it. Retry. A hub sends this only when the device says so; a damaged answer from the device, to a command that may have run, is reported as `TIMEOUT`, so a retry never repeats a command that ran. |
| 0x06 | OVERSIZE | Payload too large for the device transport. |
| 0x07 | FRAME_ERROR | Malformed frame between bridge and device, or malformed message between hub and device over Wi-Fi or BLE. |
| 0x08 | AUTH | Wi-Fi and BLE only: the hub's token is wrong. Never forwarded. The hub takes the device offline (sections 9.1.2 and 9.1.3). |
| 0x09 | DISABLED | Wi-Fi and BLE only: the device's control on that link is switched off. Never forwarded. The hub takes the device offline (sections 9.1.2 and 9.1.3). |
| 0x0A | IN_USE | Wi-Fi and BLE only: another network controller holds the device and the request did not run. Never forwarded. The hub takes the device offline (sections 9.1.2 and 9.1.3). |
| 0x10 | VC_ERR_UNKNOWN | No such command on this device's build (for example an RP2350-only command on an RP2040). |
| 0x11 | VC_ERR_DIRECTION | The command has no GET, or no SET. |
| 0x12 | VC_ERR_LENGTH | Wrong SET payload length. |
| 0x13 | VC_ERR_ADDRESS | `wValue` out of range, or non-zero for a command that addresses nothing. |
| 0x14 | VC_ERR_VALUE | A payload value out of range, or a NaN or infinite float. |
| 0x15 | VC_ERR_UNSUPPORTED | A valid value this device cannot do. |
| 0x16 | VC_ERR_BLOCKED | Not allowed on the device's transport to the hub: a USB-only command through a bridge, or a wired-only command over Wi-Fi (section 9.1.2). |
| 0x17 | VC_ERR_BUSY | Try again shortly. |
| 0x18 | VC_ERR_STATE | Not allowed in the device's current state. |
| 0x19 | VC_ERR_PIN_INVALID | The GPIO cannot be used for this function. |
| 0x1A | VC_ERR_PIN_IN_USE | The GPIO is already claimed. |
| 0x80 | NO_DEVICE | No device at this handle, or it is offline. |
| 0x81 | DENIED | The session's role does not permit this command. |
| 0x82 | TIMEOUT | The hub gave up waiting for the device (over USB at least 2 s, 5 s for bulk; see the rules below). The command may or may not have executed. |
| 0x83 | TOO_LARGE | Payload exceeds `limits.max_payload`. |
| 0x84 | RATE_LIMITED | Too many in-flight commands; see `max_inflight`. |
| 0x85 | LOCKED | Another session holds the device lock. |
| 0x86 | UNSUPPORTED | Frame type or feature this hub does not implement, or a CMD for a legacy device (section 7.4). |
| 0x87 | BAD_FRAME | Malformed Link frame. |

**Retries.** A client resends a command unchanged only on `0x01`, `0x04`,
`0x17` and `0x84`. On `0x82 TIMEOUT` it retries a read after about 150 ms and
confirms a write by reading it back, since the write may have run. Every
other code is final, and the client shows it. A refusal changes nothing on
the device. `OK` to a SET means the write passed every check and is queued;
many writes are applied by the device a moment later, so read back if it
matters.

### 8.2 CMD

Request (type 0x01, `tag` = request id chosen by the client):

```
Offset  Size  Field     Meaning
4       1     handle    Device handle
5       1     dir       0 = SET (host to device, bmRequestType 0x41)
                        1 = GET (device to host, bmRequestType 0xC1)
6       1     bRequest  Command number: the low byte of the command ID
7       1     reserved  0
8       2     wValue    The command's address (channel, output, slot...), or 0
10      2     wIndex    (page << 8) | 2: the high byte of the command ID, and
                        the vendor interface number 2; the hub forwards it
12      2     wLength   SET: payload length that follows.  GET: bytes requested.
14      n     payload   SET only, wLength bytes
```

Response (type 0x81, `tag` = the request id):

```
Offset  Size  Field     Meaning
4       1     status    Section 8.1
5       1     reserved  0
6       2     length    Payload bytes that follow (0 unless status OK on a GET)
8       n     payload
```

Rules:

- **Command ID.** A client sends command ID `id` as `bRequest = id & 0xFF`
  and `wIndex = (id & 0xFF00) | 2`. The low byte 2 names the vendor
  interface, which a USB hub needs and a bridge ignores. A request with
  `wIndex` high byte 0 names no command on paged firmware and is refused.
- **Direction is the client's statement of the USB transfer type.** Every
  GET is a read and every change is a SET, including actions that carry no
  value, which are SETs with `wLength` 0. The hub classifies by command ID
  and direction (section 6.3).
- **`wValue` is an address or 0.** Values travel in the payload. A SET
  payload must have exactly a length the command accepts.
- **Ordering.** The hub executes commands for one device strictly in arrival
  order across all sessions and answers a session's commands in the order it
  sent them, apart from coalesced value writes (section 9.1.3). Commands for different devices may interleave. A client may keep
  up to `max_inflight` requests outstanding per device; the hub answers
  `RATE_LIMITED` beyond that.
- **GET length.** A client sends the `wLength` it wants, never 0: over USB a
  read of 0 bytes returns nothing, while over UART it returns the whole
  reply, so its meaning depends on the hub. A GET response may be shorter
  than `wLength` (the firmware clamps). Clients size by `length`.
- **Bulk.** `STORE.ALL_PARAMS` (0x0240) goes through unchanged in both
  directions: a GET with `wLength` up to `max_payload`, and a SET of exactly
  the blob size (5692 bytes for wire formats 41 and 42, 5920 for 38). A SET
  whose device flag is on needs an admin (section 6.3). Clients never use the
  chunked form `STORE.ALL_PARAMS_CHUNK` (0x0241) over Link; how the hub moves
  the blob to the device is its own business (single-shot on macOS, chunked
  on a Windows hub, one UART frame on a bridge, 512-byte chunks over Wi-Fi,
  256-byte chunks over BLE).
- **Timeouts.** The hub waits long enough for its link to the device, then
  answers `TIMEOUT`. Over USB that is at least 2 s for a response and 5 s
  for bulk. A hub whose link has known, bounded timing may wait less, and
  its own specification gives the figures; a bridge on a 1 Mbaud UART waits
  about 160 ms, 280 ms for bulk (`esp32_bridge_spec.md` section 7.2). Over
  Wi-Fi a hub gives up after about 2.3 s of resends (section 9.1.2), and
  over BLE after about 6 s (section 9.1.3).
  A flash write can blind the device for about 45 ms. The device saves its
  settings by itself (section 7.16), so this can happen during any command,
  and hubs must not treat one timeout as a device loss.
- **Bootloader entry (`SYS.ENTER_BOOTLOADER`, 0x0130)** is `config` class. After it, the hub reports
  the device `offline`, then `removed` if it does not return within 60 s
  (Console hubs that were asked to install firmware handle this themselves).

### 8.3 NOTIFY

Type 0x02, `tag` = Link sequence number, incremented per notification per
session (independent of the firmware's 8-bit `seq`, which stays inside the
packet).

```
Offset  Size  Field     Meaning
4       1     handle    Device
5       1     reserved  0
6       2     origin    Session id the hub attributes this change to, or 0 if unknown
8       n     packet    Verbatim v2 notification packet, starting with version byte 0x02
```

The hub relays every non-idle packet from the device's notification channel
(USB EP 0x83, UART type 0x40 frames, or Wi-Fi notification datagrams and
their BLE twins) to
every authenticated session.
Clients parse `packet` exactly per `notification_protocol_v2_spec.md`. v1
legacy packets are never relayed; every v1 event has a v2 twin.

`origin` is the hub's best-effort attribution. The hub keeps the sessions of
its recent writes in dispatch order and, for each packet whose `source` byte
is `HOST_SET` (1), `BULK_SET` (2) or `UART` (8), consumes the oldest one made
within a short window as `origin`. Order, not recency, so a second client's
write landing before the first client's notification is read does not take
its attribution. The firmware coalesces repeated writes to one parameter, so
the queue can run ahead of the notifications; that is why this is a hint. Clients use it to suppress their own echoes and must treat
it as a hint, not a guarantee. A client must **not** suppress by `source`
alone: over Link, `HOST_SET` means "some Link client", which may be someone
else.

Over a `wifi` link the hub's own writes come back with source `UDP` (10)
instead of `HOST_SET`, so that hub consumes an entry for `UDP` and
`BULK_SET`, and not for `HOST_SET` or `UART`, which then come from a wired
host. Over a `ble` link they come back with source `BLE` (11,
`PARAM_SRC_BLE`), and that hub consumes an entry for `BLE` and `BULK_SET`
in the same way. A hub consumes an entry only for the source of its own
link. Any other wireless source comes from another host that holds the
device's wireless control (sections 9.1.2 and 9.1.3), so a hub whose link is
`usb` or `uart` never consumes an entry for `UDP` or `BLE`, and relays such
a packet with `origin` 0. Added in 1.3.

A change made by an automation on the device carries source `AUTOMATION`
(12). It never consumes an entry, whatever the link, and is relayed with
`origin` 0. `NOTIFY_EVT_CS_AUTOMATION` (0x17) and `NOTIFY_EVT_SAVE_STATE`
(0x18) carry no source byte, so they are relayed with `origin` 0 too. Added
in 1.3.

A gap in the Link `tag` sequence, or a gap in the firmware `seq`, means the
session missed events; the client re-reads state (`device.snapshot` or
`STORE.ALL_PARAMS`). The hub sends RESYNC (8.6) when it knows it dropped.

### 8.4 POLL

Type 0x03, `tag` = per-session poll sequence.

```
Offset  Size  Field     Meaning
4       1     handle    Device
5       1     slot      The session's slot from poll.subscribe
6       2     length    Payload bytes
8       n     payload   Verbatim response of the subscribed GET
```

If a poll fails (device busy, offline), the hub sends nothing for that
tick; three consecutive failures produce a `poll.error` JSON event and the
hub keeps trying at a reduced rate until the device recovers. The event is
`{"t": "poll.error", "handle": H, "slot": S, "code": "busy"|"no_device"|...,
"msg": "..."}`; `slot`, `code` and `msg` are optional and `code` reuses the
error-code vocabulary of section 7.1.

### 8.5 FWDATA

Type 0x04 from the client, `tag` = the `xfer` id from `fw.install` or
`hub.update`.

```
Offset  Size  Field     Meaning
4       4     offset    Byte offset into the image
8       n     data      Up to max_frame - 8 bytes
```

The hub answers each chunk with type 0x84, same `tag`, body `[offset u32]
[status u8]` (0 = accepted). Chunks must be sequential from 0. The hub
verifies the SHA-256 when the last byte lands and only then proceeds.

A hub may send a chunk's ack only once it has stored the chunk, so acks
also pace the client: a client sends no more than a few chunks ahead of
the acks. Two is always safe; a hub that holds fewer than two chunks
waiting says so in its own documentation.

### 8.6 RESYNC

Type 0x05, body `[handle u8][reason u8]`. The 2-byte header `tag` is
unused here: senders write 0 and receivers ignore it. Reasons: 0 = hub
dropped notifications for this session (slow reader, or a Wi-Fi link lost
them, section 9.1.2), 1 = device reattached or changed link,
2 = hub cache rebuilt. A receiver treats an unknown reason as reason 0 (re-read
state) rather than an error. The client re-reads state.

---

## 9. Hub requirements by kind

### 9.1 Console hub (USB)

- Owns the vendor interface exclusively; the local UI and all remote sessions
  go through the same command router, so ordering and attribution are the
  same for everyone.
- Maps USB results to status codes: success to `OK`, timeouts to `TIMEOUT`,
  disconnect to `NO_DEVICE`. After a STALL (`kIOUSBPipeStalled`) it reads
  `SYS.LAST_RESULT` (0x0114, 8 bytes) at once, before any other request to
  the device. When the record's command ID (u16 at offset 0), direction
  (offset 2, 1 for GET) and `wValue` (u16 at offset 4) match the stalled
  request, it forwards the result code at offset 3 as the status. Otherwise
  it forwards `0x02 ERROR`: the record is shared by every USB program on the
  computer, so another program may have overwritten it. Clients then see the
  same code from a USB hub as from a bridge.
- Probes each device with `SYS.PROTOCOL_INFO` when it attaches and treats a
  legacy device as section 7.4 requires.
- Relays EP 0x83 packets and keeps the snapshot cache.
- Implements `fw_install`, `lock`, `snapshot`, `rename`, `web`.
- May also reach boards with a radio over Wi-Fi (section 9.1.2) and over
  Bluetooth LE (section 9.1.3), choosing the link as section 9.1.4 says.

### 9.1.1 Windows Console hub

DSPi Console for Windows implements the same hub with these differences,
none of which are visible to clients:

- **Bulk transfers.** WinUSB caps a control transfer's data stage at 4096
  bytes, so a Windows hub cannot issue `STORE.ALL_PARAMS` for the 5692-byte
  blob (wire V42; the size changes with the wire format).
  It serves a client's `STORE.ALL_PARAMS` GET by running the chunked read
  (`STORE.ALL_PARAMS_CHUNK`, 0x0241, 2048-byte chunks, `wValue` the byte
  offset) and returning the concatenated blob in one CMD response, and
  serves a client's `STORE.ALL_PARAMS` SET by splitting the payload across
  chunk writes. The client sees exactly what a macOS hub would return. The
  hub must hold the device's per-device FIFO for the whole chunk session,
  because any other vendor request between chunks tears the session down.
  That includes a read of `SYS.LAST_RESULT`, so after a refused chunk the
  hub reads the reason, forwards it, and does not resume the session. If a
  client itself sends `STORE.ALL_PARAMS_CHUNK`, the hub passes it through
  unchanged on any USB hub kind, once it has classed the chunk by section
  6.3.
- **Status mapping.** WinUSB pipe stall (`ERROR_GEN_FAILURE` on the
  transfer) is a STALL, explained through `SYS.LAST_RESULT` as in section
  9.1; `ERROR_SEM_TIMEOUT` maps to `TIMEOUT`; `ERROR_DEVICE_NOT_CONNECTED` to
  `NO_DEVICE`.
- **Discovery.** Windows 10 and later resolve and advertise mDNS natively
  through `Windows.Networking.ServiceDiscovery.Dnssd` (`DnssdServiceInstance`
  to register, `DeviceWatcher` with the DNS-SD selector to browse); no
  Bonjour installation is needed. The TXT record must be written with the
  same keys as section 3.1.
- **Firewall.** An inbound listener needs a Windows Defender Firewall rule
  for the port on the Private profile. The installer adds it; the app
  detects a missing rule and offers to add it. Without the rule discovery
  works but connections time out, which users will report as "the phone
  sees it but cannot connect".
- **Firmware install** is supported: the UF2 volume appears as a drive
  letter and the existing installer path applies, so `fw_install` is
  advertised.

### 9.1.2 Wi-Fi device link

*Added in 1.3. Last updated: 2026-12-24 (firmware `61fb265`: the sound reset replaces factory reset, and `STORE.ERASE` is USB only). Previously 2026-12-21 (firmware `871ca71`: the Wi-Fi country is read only, and `RADIO.WL_SOURCES` holds the wireless source settings). Previously 2026-12-13 (firmware `fc34093`: the same messages also travel over BLE (section 9.1.3) and share one holder, open mode is on by default, DISCOVER byte 7 bit 0 and byte 64 bit 2, telemetry over BLE; the choice between links moves to section 9.1.4). Previously 2026-12-10 (firmware `908d029`: only bootloader entry is wired-only, factory reset keeps radio settings). Previously 2026-12-09 (telemetry push datagram, the wired-only list as the firmware registry flags it, policy rows for the RADIO page). Previously 2026-12-06 (one network controller at a time, open mode, firmware DISCOVER reply of 97 bytes).*

A DSPi built for a Pico W or Pico 2 W can be controlled over Wi-Fi through
its UDP control service. A Console hub may reach such a device that way, as
a third device link beside USB and UART, and reports it with `link: "wifi"`.
The device does not speak Link. The hub translates between Link and the UDP
protocol, as a bridge translates to UART. A board with a radio is not a new
platform: `SYS.PLATFORM` still reports RP2040 or RP2350, and the radio shows
as the RADIO page (0x0D) in `SYS.PAGE_LIST`.

The firmware's `Documentation/current_architecture.md` specifies the UDP
protocol in its sections "UDP control transport", "One network controller"
and "Discovery: mDNS and DNS-SD". This section gives only what a hub must do
with it.

**The UDP protocol in brief.** All integers are little-endian.

| Item | Value |
|------|-------|
| Port | 43715 by default. A device may be set to another, and the DNS-SD SRV record and the DISCOVER reply carry the port in use. |
| Request | 20-byte header: `A5`, type (SET 0x01, GET 0x02, DISCOVER 0x10, HELLO 0x20, BYE 0x21), seq u16, token[8], `bRequest`, flags 0, `wValue`, `wIndex`, `wLength`, then the payload. The hub copies the four request fields from the CMD frame (section 8.2) unchanged. |
| Reply | 8-byte header: `A5`, request type \| 0x80, seq u16, status, 0, length u16, then the payload. |
| HELLO payload | 33 bytes: client ID[8], display name[24] (UTF-8, NUL padded), flags u8 (bit 0 take control). `wLength` is 33. |
| Notification | 6-byte header: `A5 40`, 0 u16, length u16, then one notification packet exactly as on USB. One packet per datagram. |
| Control-taken notice | 30 bytes: `A5 41`, 0 u16, length u16 (24), then the new holder's display name[24]. |
| Telemetry push | 13-byte header: `A5 42`, seq u16, length u16, device time in µs u32, part, part count, subscription epoch, then sections. Sent only to a holder that subscribed with `RADIO.TELEMETRY` (below). |
| Sizes | A GET returns at most 512 bytes and a SET carries at most 512. The largest request is 532 bytes. The device drops IP fragments, so nothing longer is ever answered. |

The firmware's transport statuses over UDP are those of section 8.1, plus
three that concern only the hub's own access to the device: `0x08 AUTH`
(wrong token), `0x09 DISABLED` (Wi-Fi control switched off) and `0x0A IN_USE`
(another network client holds control and the request did not run). A hub
never forwards these three. It answers the client's command `0x80 NO_DEVICE`
and handles the device as this section says.

**Wi-Fi control, the token and open mode.** Wi-Fi control is off by default.
It can be switched on only over USB, with the `RADIO.CTRL_CONFIG` SET
(0x0D40), enable bit 0x01. The device then runs in one of two modes, which
apply to BLE control (bit 0x02, section 9.1.3) in the same way.

- **Token mode.** `RADIO.CTRL_TOKEN` (0x0D41) stores an 8-byte
  token, and every request but DISCOVER must carry it. It is an access
  check, not encryption: it crosses the network in the clear in every
  request, which the threat model of section 6.4 accepts.
- **Open mode** (enable bit 0x04 of `RADIO.CTRL_CONFIG`, settable over USB
  only). It is **on by default**: a device's radio settings start with it on
  and Wi-Fi control off, and `RADIO.WIFI_FORGET` scope 1 returns them to
  that. A device whose radio settings were stored by older firmware keeps
  the bit it stored. The device accepts every request without checking the
  token, and its bad-token rate limit does not apply. A token may stay
  provisioned and is not checked. Open mode changes nothing while Wi-Fi
  and BLE control are both off.

A hub handles the token as follows.

- A Console hub provisions a device itself, while the device is attached
  over USB and only when its local user asks. It writes 8 bytes from a
  cryptographic random source to `RADIO.CTRL_TOKEN`, enables the service
  with `RADIO.CTRL_CONFIG`, and stores the token in the platform keychain
  keyed by the device's serial.
- A hub that finds a token already provisioned (flag 1 in byte 1 of the
  `RADIO.CTRL_CONFIG` GET) but holds none for that serial asks its user
  before overwriting it. A token cannot be read back, so replacing it locks
  out whoever holds the old one.
- In token mode a hub adopts a device over Wi-Fi only with a token it
  provisioned itself. A hub that has never had the device on USB has no
  token and cannot adopt it.
- In open mode a hub needs no token, so it may adopt a device it has never
  had on USB. It sends its stored token if it has one, and 8 zero bytes
  otherwise. It adopts an open-mode device only once its local user has
  chosen that device (by serial), never merely because DISCOVER found it.
- The token never leaves the hub. No Link message, `hub.config`,
  `hub.stats` reply, info document or log carries it. The hub answers a
  client's `RADIO.CTRL_TOKEN` SET with `0x81 DENIED` whatever its role,
  because a token set by a client would replace the hub's own.

**Discovery and identity.** A hub finds Wi-Fi devices in either or both of
two ways.

- It browses `_dspi._udp` (section 3.4) and resolves each instance to an
  address and port. The TXT keys are `txtvers`, `wire` (the UDP framing
  version), `vc` (the vendor protocol major), `plat`, `fw` and `sn` (the
  serial). A device advertises only while Wi-Fi control is on. The TXT
  record says nothing about open mode or the holder of control.
- It sends DISCOVER to each interface's subnet broadcast address, or to one
  address. Sending only to 255.255.255.255 is not enough, because some hosts
  route the limited broadcast into a VPN interface. The device answers only
  while Wi-Fi control is on, and needs no token for it, in either mode.

The DISCOVER reply payload is 97 bytes. It only ever grows at its end, so a
hub reads the fields it knows and ignores any that follow.

| Offset | Size | Field |
|--------|------|-------|
| 0 | 1 | UDP framing version, 1 |
| 1 | 1 | Platform, 0 RP2040, 1 RP2350 |
| 2 | 4 | Firmware major, minor, patch, beta |
| 6 | 1 | Vendor protocol major |
| 7 | 1 | Flags: bit 0 a token is required (clear while open mode is live), bit 1 a token is provisioned. Read open mode from offset 64. |
| 8 | 6 | Radio MAC |
| 14 | 2 | UDP control port |
| 16 | 32 | Device name, UTF-8, NUL padded |
| 48 | 16 | Serial, ASCII, the same 16 characters as `SYS.SERIAL` |
| 64 | 1 | Holder flags: bit 0 open mode on, bit 1 control held, bit 2 the holder is on BLE |
| 65 | 8 | Holder's client ID, zero while free or held by an anonymous client |
| 73 | 24 | Holder's display name, UTF-8, NUL padded |

A hub skips a device whose framing version is not 1 or whose reply is
shorter than 97 bytes, since such firmware predates the rules below. It
identifies a device by the serial at offset 48 (or the TXT key `sn`), looks
up the token it stores for that serial, or checks offset 64 for open mode,
and sends nothing more to a device it may not adopt. It then claims control
(below), probes `SYS.PROTOCOL_INFO` (section 7.4) and reads `SYS.SERIAL`,
and attaches the device only if that serial matches. Apart from the name in
the reply to a refused HELLO, information about the holder comes from
DISCOVER only. A hub that does not hold control gets `IN_USE` for every other
request.

**One network controller.** The device takes UDP control from one network
client at a time, the holder, and sends notifications to the holder only.
Wi-Fi and BLE share this one holder, under the same rules (section 9.1.3).
USB, UART and I2C control are never blocked and work alongside the holder.
For each Wi-Fi device it adopts, the hub is one network client, and its
Link sessions reach the device only through it. The device's rules, in
brief:

- A HELLO while nobody holds control claims it. So does a GET or SET, for an
  anonymous client.
- HELLO, GET, SET and BYE from anyone but the holder get `IN_USE` and do not
  run. The reply to a refused HELLO carries the holder's display name.
- A HELLO with the take flag displaces the holder at once. The displaced
  holder is sent one control-taken notice, best effort, and gets `IN_USE`
  for every later request. The device never restores a previous holder.
- A HELLO carrying the holder's own non-zero client ID from a new address or
  port moves control there silently.
- BYE from the holder releases control at once.
- Control lapses 10 s after the holder's last request of any kind.
- A change of holder ends any chunked bulk transfer the old holder had open.
  A chunk sent afterwards is answered `0x18 VC_ERR_STATE`, and a hub that
  regains control restarts the transfer from offset 0.

**Hub identity.** A hub sends the same client ID and display name in every
HELLO to every device.

- The client ID is the first 8 bytes of the hub id `hid` (section 3.1), so
  that it never changes for the life of the installation and a client can
  match a holder to a hub it can see. A restarted hub therefore resumes
  control silently if it returns within the 10 s lapse. The ID is not a
  credential: DISCOVER publishes it, and any client that may send requests
  can present it.
- The display name is the hub's user-visible name (`hub.name`, section 7.2),
  cut to 24 bytes at a UTF-8 character boundary, so the user sees the same
  name in "in use by" that they see in their list of hubs. When the hub is
  renamed it sends HELLO with the new name to each device it holds.

**Claiming, keeping and releasing control.**

- **At adoption** the hub sends HELLO with its identity and the take flag
  clear. `OK` means it holds control. `IN_USE` means another client holds
  it: the hub lists the device `offline` with `offline_reason` `in_use` and
  `holder` from the reply and from DISCOVER (section 7.4), sends it nothing
  more but DISCOVER, and re-reads DISCOVER every 3 s. When DISCOVER shows the
  device free, the hub sends HELLO again without the take flag.
- **Keeping control.** Any request keeps control for 10 s. When the hub has
  sent the device nothing for 3 s, it sends HELLO with its identity and the
  take flag clear. This leaves at least three chances inside the lapse.
- **Releasing.** A hub that deliberately stops using a device it holds sends
  BYE: when it shuts down, when it moves the device to USB (section 9.1.4),
  and when its user removes the device from the hub. It does not wait for the reply
  beyond the usual resends.
- **Losing control.** A control-taken notice, or `IN_USE` to any request
  while the hub believed it held control, means another client has taken
  control. The hub completes any command in flight with `0x80 NO_DEVICE`,
  sets the device `offline` with `offline_reason` `taken` and `holder` (the
  name from the notice or from DISCOVER), and sends the device nothing more
  but DISCOVER. Its sessions' polls end as for any offline device (section
  7.6).

**A displaced controller never takes control back by itself.** This is the
rule that stops two hosts taking a device from each other in a loop, and
every hub and every other network client must follow it.

- A hub sets the take flag only on a person's explicit request, made at the
  moment of the request, for that device. No timer, retry, reconnect,
  change of link or start-up path may set it.
- After losing control, a hub does not claim the device again, even once
  DISCOVER shows it free, until a person asks it to. Until then the device
  stays listed `offline` with `offline_reason` `taken`, and the hub updates
  `holder` from DISCOVER, showing the device as free when it is.
- A plain HELLO without the take flag cannot displace anyone. A hub that has
  restarted, and so holds no record of having been displaced, adopts the
  device as at adoption above.

**Taking control.** In this version only the hub's local user can ask the
hub to take control, for example through a "Take control" action beside "In
use by Studio Mac". The hub then sends HELLO with the take flag, and on `OK`
brings the device `online` with RESYNC reason 1. This version defines no
Link message for it, so no Link client, admin included, can take control
through a hub. A Link client that finds a device `offline` with
`offline_reason` `in_use` or `taken` shows the holder's name. If it can see
another hub that lists the same serial `online`, preferring the hub whose
`hid` matches `holder.id`, it uses the device through that hub instead.
Otherwise it tells the user that control can be taken at the hub.

**Requests, resends and timeouts.**

- One request is in flight per device. The device remembers only the last
  SET it ran (by source address, port and seq), so with two SETs
  outstanding a resend of the first would run it again. The Link router
  already serialises per device (section 8.2).
- Each new request takes the next seq. A hub starts from a random seq, so
  that a seq left over from an earlier run is not taken for a resend.
- With no reply the hub resends the same datagram with the same seq after
  150, 300, 600 and 1200 ms, four sends in all, and then answers `TIMEOUT`
  after about 2.3 s. This is the schedule of the firmware's own UDP client.
  The device sets no figure. A resent SET the device already ran is
  answered from its saved result and not run again. A resent GET runs again,
  which is harmless.
- The hub forwards the reply status as section 8.1 says. While a USB host
  is mid-transfer the device answers `0x01 BUSY`, which the client retries.

**Wired-only commands.** The device refuses some commands over Wi-Fi and BLE
with `0x16 VC_ERR_BLOCKED`, and the hub forwards it. Since firmware `908d029`
the registry flags one SET `WIRED_ONLY`: bootloader entry
(`SYS.ENTER_BOOTLOADER`, 0x0130). The sound reset, every pin assignment, the
I2S clock pins and modes, MCK, control surface bindings and the Wi-Fi enable
are allowed. Neither the sound reset nor a discarded hold (section 7.16)
touches the device's radio settings, so the link survives both. A
`RADIO.WIFI_ENABLE` SET of 0 takes the device off the network, so it may go
unanswered. Every USB-only command is refused too, which includes
`STORE.ERASE` (0x0231), `MEAS.RTA_BANDS_ALL` (0x0926), the Wi-Fi network
setup, the token, `RADIO.RESTART`, the `RADIO.CTRL_CONFIG`,
`RADIO.WL_SOURCES`, `RADIO.VBAN_NAME`, `RADIO.BT_AAC_CONFIG` and
`RADIO.BT_APTX_CONFIG` SETs and the UART and I2C transport config SETs. So no
wireless client can switch Wi-Fi or BLE control on or off. Clients behind a
wireless link poll `MEAS.RTA_BANDS` (0x0923) per channel, as behind a bridge.
The firmware's architecture document lists every refused command. A client
treats 0x16 as a final refusal and may tell the user to connect the board over
USB.

**Bulk.** The device refuses `STORE.ALL_PARAMS` (0x0240) over Wi-Fi with
0x16 and takes `STORE.ALL_PARAMS_CHUNK` (0x0241) instead, in chunks of up to
512 bytes with `wValue` the byte offset. The hub serves a client's
`STORE.ALL_PARAMS` GET and SET as a Windows hub does (section 9.1.1), with
these differences.

- Other requests may run between chunks without ending the session, so the
  hub need not hold the device's queue for the whole transfer.
- The device ends a session that sees no chunk for 500 ms, so the hub sends
  each chunk as soon as the last is answered.
- A GET session closes once its last chunk is sent. If that reply is lost,
  the resend is answered `0x18 VC_ERR_STATE` and the hub reads again from
  offset 0. Any earlier chunk may simply be resent.
- A resent SET chunk is answered from the device's saved result, so a lost
  reply does not break the session.
- A USB host and the Wi-Fi holder share the device's bulk buffer. While one
  holds it the other gets `0x04 BULK_LOCKED`, which the client retries.

A 6 KB blob takes about 50 ms over Wi-Fi.

**Notifications.** The holder is the device's one notification peer, so a
hub that holds control receives notifications and a hub that does not
receives none. The hub relays each notification datagram as a NOTIFY frame
(section 8.3). Datagrams are not acknowledged. A lost one shows as a gap in
the firmware `seq`, and the client re-reads. When the hub claims or regains
control it sends RESYNC reason 1, since notifications in the gap are lost.

**Telemetry push.** A holder may subscribe with the `RADIO.TELEMETRY` SET
(0x0D47, 10 bytes). The device then sends it one telemetry datagram per
interval, carrying the replies of a fixed set of display GETs (`MEAS.LEVELS`,
`MEAS.RTA_BANDS` per channel and a few status reads) byte for byte. A BLE
holder may subscribe too, with an interval of at least 250 ms (section
9.1.3). The device refuses the SET with `0x16` on USB, UART and I2C, so only
a hub with a `wifi` or `ble` link can use it. The datagram is not a notification: a hub
never relays it as a NOTIFY frame. A hub that subscribes may answer the
covered GETs, its own and its sessions' polls alike, from the latest push
instead of sending them to the device. The firmware's architecture document
("Telemetry push") gives the subscription and section layouts.

**One device, several links.** A device the hub can reach over USB, Wi-Fi
and BLE is one device object with one handle, keyed by serial, on one link
at a time. Section 9.1.4 gives the order of preference and when a hub may
change link in place.

While the hub reaches a device over USB, another host may hold its wireless
control, over Wi-Fi or BLE. Both are allowed at once, and both see every
change.

- Link clients receive the other host's changes as NOTIFY frames with
  `origin` 0 and source byte `UDP` (10) or `BLE` (11).
- The other host receives the Link clients' changes as notifications with
  source `HOST_SET`.
- The two can still interleave writes to one parameter. Link locks (section
  7.7) do not reach the other host.

**Liveness.** Every reply counts as a sign of life, and the 3 s HELLO keeps
one coming. When the device has answered nothing for 10 s, it has also let
the hub's control lapse. The hub sets it `offline` with `offline_reason`
`unreachable`, which ends its polls (section 7.6), and keeps trying with
DISCOVER and HELLO without the take flag. A successful claim within the 60 s
retention brings it back `online` with RESYNC reason 1. After that the hub
sends `device.removed`. A device listed `offline` with `offline_reason`
`in_use` or `taken` is kept, not removed, for as long as DISCOVER still finds
it, so the user can see who holds it.

Some answers take the device `offline` at once.

- `0x09 DISABLED`, or the withdrawal of its DNS-SD service: Wi-Fi control
  was switched off. `offline_reason` is `disabled`.
- `0x08 AUTH`: the device's token was replaced over USB, or open mode was
  switched off on a device the hub adopted without a token. `offline_reason`
  is `auth`. The hub sends it nothing more with the old token (the device
  stops answering bad tokens after 8 in 10 s) and tells its local user to
  provision it again over USB.
- In open mode with Wi-Fi control off the device answers nothing at all, so
  the hub sees it as `unreachable`.

**Latency.** On the measured Pico W a round trip has a median near 2 ms
and a 99th percentile near 11 ms, so with one request in flight a device
takes a few hundred requests a second. A hub grants polls on a `wifi` device
with room left for commands, as a bridge does (section 9.2).

**Security.**

- In token mode, anyone on the network who sees one request has the token,
  and with it can take control. Link's roles and PIN protect only the path
  through the hub.
- In open mode, which is the firmware default, anyone on the network (or in
  Bluetooth range, while BLE control is on) can take control of the device, or
  present the holder's client ID (published by DISCOVER) from a new socket
  and move control to itself silently, with no notice to the hub. They can
  then do anything the UDP protocol allows, which is everything but
  bootloader entry and the USB-only commands, whatever role they would have on the hub. Link roles
  still apply to every session on the hub side, but they do not protect the
  device itself. A hub shows that a device is in open mode wherever it
  shows the device's Wi-Fi state.
- Open mode, like the token, is set only over USB. The `RADIO.CTRL_CONFIG`
  SET is *config*, so only an `admin` session can switch it through a USB
  hub. The same holds for the Wi-Fi and BLE enable bits.

**Hub kinds.** Only Console hubs offer Wi-Fi and BLE links in this version.
A bridge reaches its device over UART, which no network controller ever
blocks (section 9.2). Any hub that later offers a Wi-Fi or BLE link follows
this whole section, the rule against taking control back first of all.

**Decisions awaiting the owner.** Each of the following is this draft's
recommendation, not yet confirmed.

1. Who may take control. Recommended: the hub's local user only, with no
   Link message, as written above. The alternative is a `device.take`
   request (admin only, behind a new `take` capability) that sets the take
   flag on an admin client's explicit request.
2. Hub client ID. Recommended: the first 8 bytes of `hid`, so clients can
   tell which hub holds a device. The alternative is a separate random ID per
   installation, which hides the link between hub and holder.
3. Hub display name. Recommended: the hub's name exactly as it appears in
   `hello` and DNS-SD, with no added marker. The alternative is a marker such
   as a " (hub)" suffix, which costs 6 of the 24 bytes.
4. Claiming after displacement. Recommended: after a control-taken notice
   or `IN_USE`, a hub claims the device again only when a person asks, even
   once it is free, but claims it as usual after its own restart. The
   alternative lets a hub claim a device DISCOVER shows free, never with the
   take flag.
5. Open-mode adoption. Recommended: a hub adopts an open-mode device only
   after its local user chooses it once. The alternative is adopting every
   open-mode device DISCOVER finds, which would let any Console on the
   network claim every free open-mode DSPi.
6. Resend schedule. Recommended: the firmware client's 150, 300, 600 and
   1200 ms waits (about 2.3 s to `TIMEOUT`), in place of the earlier draft's
   four sends 250 ms apart (about 1 s). DSPi Console implements these
   figures (`WiFiTuning.resendSchedule`).
7. Hub timers: the 3 s HELLO and the 3 s DISCOVER while a device is in
   use. These are hub choices, not firmware figures. Only the 10 s lapse
   comes from the firmware. The USB-to-Wi-Fi failover window of earlier
   drafts is gone: a hub no longer fails over from USB (section 9.1.4).
8. Firmware without the one-controller rules. Recommended: a hub skips a
   device whose DISCOVER reply is shorter than 97 bytes. Such firmware was
   never released.
9. Field names. `offline_reason` and `holder` in the device object, and the
   reason values `in_use`, `taken`, `auth`, `disabled` and `unreachable`
   (section 7.4).
10. Policy rows. The policy table now classes the RADIO page and the radio
    and Bluetooth bench DIAG commands, from firmware `de9684d`: every GET
    *read*, every RADIO SET *config* but two, and the bench DIAG SETs
    *config*. The exceptions are `RADIO.BT_REMOTE` (0x0D56), a play, pause or
    track press sent to the connected phone, which is *control* like
    `ROUTE.USER_MUTE`, and `RADIO.VBAN_STATUS` (0x0D4A), whose SET only
    clears counters, which is *control* like `SYS.STATS_RESET`. The
    alternative is *config* like the rest of the page.

### 9.1.3 Bluetooth LE device link

*Added in 1.3. Last updated: 2026-12-24 (bulk size at wire V42). Previously 2026-12-21 (firmware `7923963`: BLE control stops while a Wi-Fi audio stream plays). Previously 2026-12-13 (firmware `a379cce`, `e88a93d` and `fc34093`: BLE control).*

A DSPi with a radio can also be controlled over Bluetooth Low Energy. A
Console hub may reach such a device that way, as a fourth device link, and
reports it with `link: "ble"`. The device does not speak Link over BLE
either. Every BLE message is byte for byte a message of the UDP protocol of
section 9.1.2: the same request and reply headers, token, HELLO, BYE,
DISCOVER, notifications, control-taken notice and telemetry push. Only the
carrier changes, so the hub translates exactly as for `wifi`.

The firmware's `Documentation/Features/ble_control_spec.md` specifies the
carrier: advertising, the GATT service, MTU, fragmentation, ordering and the
idle disconnect. This section gives only what a hub must do differently
from section 9.1.2. Everything in section 9.1.2 applies over BLE unless this
section says otherwise.

**Enabling.** BLE control is off by default. It is bit 0x02 of the
`RADIO.CTRL_CONFIG` SET (0x0D40), which is USB only, as for Wi-Fi control.
The two bits are independent: BLE control works with Wi-Fi control off and
with the device off the network. The token and open mode (section 9.1.2) are
shared by both, so a device in token mode needs the same token over BLE.
Flag 16 of the `RADIO.CTRL_CONFIG` GET says BLE control is running, and
`RADIO.BLE_STATUS` (0x0D48, GET only, any transport) reports the link.

**Discovery and identity.** The device advertises its service only while BLE
control is on and no central is connected. The advertisement carries no
serial. A hub identifies a device by connecting and sending DISCOVER, which
needs no token and never claims control, and reads the serial at offset 48.
It then adopts the device under the same rules as over Wi-Fi: only with a
token it provisioned itself, or in open mode once its local user has chosen
the device. While a central is connected the device advertises to no one
else, so a hub disconnects as soon as it stops using the link. The device
also drops a central that has sent no request for 30 s.

**One holder for Wi-Fi and BLE.** The device has one holder of wireless
control, whichever link it came in on. A BLE client and a Wi-Fi client
contend for it exactly as two Wi-Fi clients do (section 9.1.2, "One network
controller").

- A wireless client is told who holds control: the reply to a refused HELLO
  carries the holder's name, and DISCOVER carries it too, with byte 64 bit 2
  set while the holder is on BLE. It may take control only with the take
  flag, on a person's request (section 9.1.2).
- A displaced holder gets one control-taken notice on its own link, Wi-Fi or
  BLE. The rule against taking control back holds across links. A hub that
  lost control on one link does not claim the device on its other link.
- A HELLO carrying the holder's client ID moves control silently, from either
  link to the other. A hub therefore uses the same client ID on both links,
  which section 9.1.2 already requires.
- A BLE disconnect frees a BLE holder at once.
- USB, UART and I2C are never part of this arrangement. They are never
  blocked and work alongside the holder.

**Attribution.** A change made over BLE carries source `BLE` (11,
`PARAM_SRC_BLE`). A hub with a `ble` link attributes that source to its own
sessions' writes, as a hub with a `wifi` link does for `UDP` (sections 7.15
and 8.3). Any other hub relays it with `origin` 0.

**A slow link.** On the measured link (Pico W, macOS central) a round trip
takes about 60 ms, and the device takes one request at a time. That is about
16 requests a second, against a few hundred over Wi-Fi.

- **One request in flight.** A second request before the first reply is
  complete is dropped or cuts that reply off. The Link router already
  serialises per device (section 8.2).
- **Coalesce repeated value writes.** A hub should send only the newest of
  a session's waiting SETs to one command and address, and answer each
  superseded SET with the status of the write that replaced it. Only plain
  value writes merge. A zero-length SET, a bulk transfer, or a command that
  writes flash, restarts something or is USB only never merges. Without
  this, a dragged control leaves the device seconds behind. A superseded
  SET is answered after the commands queued behind it, the one exception to
  the answer order of section 8.2.
- **Prefer push telemetry.** The `RADIO.TELEMETRY` SET (0x0D47) works over
  BLE, with an interval of at least 250 ms. The device raises a shorter one
  to 250 ms, and the GET shows the interval in use. A push is at most 276
  bytes, so a full set of sections generally comes in two parts. A hub
  answers covered polls from the latest push, as over Wi-Fi (section 9.1.2),
  and grants other polls with room left for commands.
- **Sizes.** A request is at most 276 bytes, so a SET carries at most 256
  bytes and a GET returns at most 268. Every ordinary command fits.
- **Bulk.** The hub moves the bulk block with `STORE.ALL_PARAMS_CHUNK` in
  256-byte chunks in both directions, under the chunk rules of section
  9.1.2. The device cuts a longer GET chunk to 268 bytes without an error, so
  the hub advances by the length it received. The 5692-byte V42 block takes
  about 1.4 s.
- **Resends.** The link layer retransmits, so a message is lost only when
  the device drops it. The firmware recommends a resend after 1 s with the
  same seq. DSPi Console waits 1, 2 and 3 s across three sends, about 6 s
  before `TIMEOUT`. A disconnect ends every outstanding request at once.

**Notifications and liveness.** The hub relays each notification message as
a NOTIFY frame, as over Wi-Fi. Over BLE the device sends each notification
exactly once while the link and the holder stay the same, though a client
must still tolerate a repeated firmware `seq`. The 3 s HELLO keeps both
control (10 s lapse) and the connection (30 s idle disconnect). A disconnect
counts as no answer under section 9.1.2, "Liveness".

**Stopped during a Wi-Fi audio stream.** Firmware built with AirPlay, which
the standard RP2350 image is, stops BLE control while an AirPlay or VBAN
stream plays as the selected input, but only while Wi-Fi control is on. The
device disconnects the central, does not advertise and refuses new
connections. BLE control returns 5 s after the stream's last audio.

- The hub sees an ordinary disconnect with reason 0x13, which has other
  causes too. Control is freed, and a command in flight may or may not have
  run, so the hub does not replay it.
- The hub may move the device to Wi-Fi in place (section 9.1.4). If it
  cannot, the device goes `offline` as for any lost link, and the hub adopts
  it again, without the take flag, once it advertises.
- `RADIO.BLE_STATUS` (0x0D48) byte 1 bit 64, read over any other link, says
  that a stream is holding BLE control off.
- With Wi-Fi control off, BLE control keeps running during a stream.

**Security.** The link is never encrypted and the device does not pair. A
hub must not pair or bond with it. In token mode the token crosses the air in
every request, so anyone in radio range with a sniffer can capture it. In
open mode anyone in range can take control. The rest of section 9.1.2,
"Security", applies.

**Hosts without Bluetooth.** BLE is optional for every hub. A host with no
Bluetooth radio, or whose user has not granted Bluetooth permission, never
offers a `ble` link, and nothing else changes. DSPi Console asks for
Bluetooth permission only once it knows of a device with BLE control on.

**Hub kinds.** Only Console hubs offer BLE links in this version. A bridge
does not (section 9.2).

### 9.1.4 One device, several links

*Added in 1.3. Last updated: 2026-12-13 (owner decision: a hub never fails over from USB, and may move in place between Wi-Fi and BLE and up to USB. Replaces the paragraph "One device, two links" of section 9.1.2).*

A device the hub can reach over more than one of USB, Wi-Fi and BLE is one
device object with one handle, keyed by serial. The hub uses one link for it at a time.

**One route, chosen by the hub.** The order of preference is USB, then
Wi-Fi, then BLE. A hub lists each device once and picks the link itself.
`link` in the device object reports the link in use. Clients do not choose
between a hub's links, and this version defines no message for it. A client
that can see the same serial on two hubs chooses between hubs, as section
9.1.2 ("Taking control") says.

**A link change never changes the board.** Whatever link the hub moves to,
the session stays on the same serial and the same handle.

**While on USB.** `link` is `usb`, and the hub holds no wireless control of
the device. Over Wi-Fi it sends nothing beyond DISCOVER, and it keeps no BLE
connection to the device open.

**USB lost means the device is disconnected.** A hub must not fail over in
place from USB to a wireless link. Losing USB almost always means the board
lost power.

- The hub handles the loss as any detach. Commands in flight complete with
  `NO_DEVICE`, polls end (section 7.6), and the device goes `offline` with
  its handle retained for 60 s, then `device.removed`.
- If the device reappears on any link, it arrives as a device arriving. Over
  Wi-Fi or BLE the hub adopts it as section 9.1.2 says, never with the take
  flag. Within the 60 s retention it comes back `online` under its handle
  with RESYNC reason 1, and after it with `device.added`.

**Moving in place.** A hub may move a device in place between Wi-Fi and BLE,
and from either up to USB when USB appears.

- The hub takes control on the new link before it leaves the old one. To a
  wireless link it sends HELLO with its usual identity and the take flag
  clear, which moves control silently because the client ID matches. To USB
  it attaches the device and checks `SYS.SERIAL` against the device it
  holds. Then it stops using the old link: BYE when the old link is wireless
  and the new one is USB, and a disconnect when the old link is BLE.
- Once the new link holds control, the hub sends nothing more on the old
  wireless link. A HELLO there with the same client ID would move control
  back.
- On success the device stays `online` with the same serial and handle,
  `device.changed` reports the new `link`, and every session gets RESYNC
  reason 1. Sessions, polls and locks are kept. A command in flight on the
  old link completes with `NO_DEVICE` or `TIMEOUT`, and the hub does not
  replay it.
- If the new link refuses or does not answer, the hub stays on the old one.
- If the wireless link in use goes quiet, the hub may claim the device on
  its other wireless link the same way, without the take flag, and keep it
  in place if that succeeds. A refusal there ends the attempt, because the
  two links share one holder. Otherwise the device goes `offline` as
  section 9.1.2, "Liveness", says.
- A hub that has lost control, or found another client holding it
  (`offline_reason` `taken` or `in_use`), never tries its other link to get
  it (section 9.1.3).

### 9.2 Bridge hub (UART)

- Requires the device's UART control interface enabled over USB once, with
  `notify_enable = 1` and a baud of 1000000 (recommended) or 921600 (the
  5692-byte V42 bulk read takes about 57 ms at 1 Mbaud, 494 ms at 115200).
  The firmware refuses the enabling command (the `XPORT.UART_CONFIG` SET,
  0x0B10) on the UART itself with `0x16`, so a bridge cannot do this step.
  The bridge reads `XPORT.STATUS` (0x0B12) and the `XPORT.UART_CONFIG` GET
  when the device appears and reports `uart_live` and `notify_enable`.
- Attaches only paged firmware. It refuses a legacy device and does not list
  it, because it cannot install firmware; it tells the user to update the
  board over USB with DSPi Console.
- Follows the analyser rules in section 7.15: tracks which sessions are
  watching and swallows `MEAS.RTA_STOP` while another session is.
- Obeys the one-request-in-flight rule on the UART: the Link router
  serialises per device anyway, so this costs nothing.
- Forwards the UART `status` byte verbatim; wraps UART timeouts as `TIMEOUT`.
- Cannot serve USB-only commands. The device refuses them on the UART with
  `0x16 VC_ERR_BLOCKED`: `MEAS.RTA_BANDS_ALL` (0x0926), so clients behind a
  bridge poll `MEAS.RTA_BANDS` (0x0923) per channel instead, `STORE.ERASE`
  (0x0231), the chunked bulk commands, the SETs of the transport
  configuration, and on a board with a radio `RADIO.RESTART`, the token and
  the SETs of the stored Wi-Fi network, Wi-Fi control, AirPlay and Bluetooth
  settings. The `RADIO.TELEMETRY` SET is refused too (section 9.1.2). Non-bulk
  `GET` replies are up to 256 bytes and arrive whole (`SYS.PROTOCOL_INFO`
  reports the device's limits). A bridge caps every `SET` payload at 64 bytes,
  except the `STORE.ALL_PARAMS` SET, so a longer `SET` answers `OVERSIZE`.
- Relays type 0x40 UART notification frames as NOTIFY. Because a busy request
  stream starves UART notifications, the bridge must leave idle gaps: a
  minimum of 2 ms between the end of one response and the start of the next
  request is enough for the firmware to emit queued notifications.
- Advertises a `poll_budget_bps` that fits the baud rate after leaving half
  the bandwidth for commands and notifications (about 40000 bps at 1 Mbaud).
- Omits `fw_install`. Firmware updates for a bridged device need physical USB
  access until the firmware gains a UART-side update path.
- Reaches its device over UART only, and does not offer a Wi-Fi or BLE
  device link (sections 9.1.2 and 9.1.3). No network controller ever blocks
  the UART, so a bridge keeps working while another host holds the device's
  wireless control, and it relays that host's changes with source `UDP`
  (10) or `BLE` (11) and `origin` 0 (section 8.3).
- Stores tokens, the hub id, the hub name and device names in non-volatile
  storage. Stored device names follow the order and adoption rules of section
  7.4; for name-capable firmware they are only a fallback.
- Joins its first network through a setup procedure outside this protocol,
  and is administered afterwards through sections 7.10 to 7.14.
- Uses a fixed PIN (`pin_source: "fixed"`) when `pin` mode is on, because it
  has no screen on which to show a window PIN.

`spec/esp32_bridge_spec.md` specifies the reference bridge built on these
rules.

---

### 9.3 Shared artefacts across implementations

Several tables in this protocol are policy, not code, and every hub and
client needs the same copy. They are published alongside this spec as
machine-readable files so that no implementation hand-transcribes them:

| File | Content | Used by |
|------|---------|---------|
| `policy/commands.json` | Every firmware command ID with its `PAGE.NAME` and a class (`read`, `control`, `config`) for each direction it has. | Hubs (authorization), clients (greying out controls), tests (coverage). |
| `policy/firmware/dspi_commands.json`, `legacy_map.json` | The firmware's command registry and its old-to-new opcode map, copied from the firmware repository, so CI can check that the policy table names every command. | Tooling and tests. |
| `fixtures/frames/*.bin` + `frames.json` | Byte-exact CMD, NOTIFY, POLL, FWDATA and RESYNC frames with their decoded meaning. | Codec tests in every language. |
| `fixtures/messages/*.json` | Valid and invalid control-plane messages with the expected reply or error code. | Control-plane tests. |
| `fixtures/device/bulk_v42.bin`, `levels.bin`, `platform.bin` | Replies captured from a real RP2350 to `STORE.ALL_PARAMS`, `MEAS.LEVELS` and `SYS.PLATFORM`, with the decoded values in the `capture.json` sidecar. The build is one on the way to beta 4 and still reports beta 3. | Decoder tests, so Swift, C#, TypeScript and Kotlin all decode the same bytes to the same numbers. |
| `conformance/` (planned, not yet in the repository) | A reference client that drives any hub through the checklist in section 12, and a reference hub (Python, on the existing `tools/dspi_test` USB layer) that any client can be tested against. | CI for every implementation. |

An implementation embeds `policy/commands.json` as a resource and records the
spec version it was taken from. A hub must treat a command ID, or a
direction of one, absent from its embedded table as `config`.

Each row is an object such as
`{"id": 1360, "name": "ROUTE.MASTER_VOLUME", "classes": {"get": "read", "set": "control"}}`
with an optional `note`. `classes` has one entry per direction the command
has. The table gives both bulk SETs (0x0240 and 0x0241) as `control`, and
their notes point to the one rule a row cannot hold: with the device flag on
they are *config* (section 6.3). The table is reviewed by hand: a new firmware
command is added with the class of the 1.1.6 command it replaces, if any, and
otherwise by judgement. The 1.2 table, keyed by `code` (the 1.1.6 opcode), is
retired.

## 10. Versioning and compatibility rules

1. The URL path carries the major version (`/dspi/v1`). A hub may serve
   several majors on different paths during a transition.
2. `hello.proto.minor` is additive. A client uses only what the hub's `caps`
   and minor version say exist.
3. JSON: unknown fields ignored by both sides; unknown request types get
   `unknown_type`; unknown events are dropped.
4. Binary: `flags` bits and reserved bytes are 0 when sent and ignored when
   received; unknown frame types are dropped or answered `UNSUPPORTED`.
5. Status codes 0x00..0x7F are the firmware's and are forwarded verbatim,
   apart from the wireless access statuses 0x08, 0x09 and 0x0A, which the hub
   consumes (sections 9.1.2 and 9.1.3). Link codes live at 0x80 and above.
6. Firmware compatibility is otherwise not Link's concern. A client gates
   features on the device's own reports (`SYS.PAGE_LIST`,
   `SYS.PAGE_COMMANDS`, `SYS.COMMAND_INFO` and the bulk wire-format version,
   with `SYS.PLATFORM` for the chip) exactly as it does over USB. The hub passes commands
   through even when it does not know them. The one exception is the firmware
   generation: a hub reports it in the device object and forwards nothing to
   a legacy device (section 7.4).
7. Link needs firmware 1.1.7. The full feature set of this document needs
   1.1.7 beta 4 or later. Earlier 1.1.7 betas still attach, but their STORE
   page is below revision 3 and section 7.16 does not describe them. The
   policy table names the commands of the newest firmware. On an older beta
   the commands removed since are open to an admin only, with one exception:
   0x0230, now the *control* command `STORE.RESET_SOUND`, is factory reset
   there, which also switches the input to USB and can reset the wiring. A
   client must not send a reused ID (section 13.1) to such a device by its
   new meaning. An older beta knows no device flag either. It applies the
   wiring in a bulk SET or a preset when its own output-config mode says so.
8. A client gates on what the device reports about its commands and never on
   `fw` and `fw_beta`. A build made between two betas reports the earlier
   one. The STORE page at revision 3 in `SYS.PAGE_LIST` (0x0111) means the
   saving rules of section 7.16 apply. `SYS.COMMAND_INFO` (0x0113) answers for
   one command, and the bulk header gives the wire version.
9. The hub's authorization table is the one place where a new firmware
   command needs hub attention: an unlisted command ID is treated as *config*
   (admin only) until classified, which fails safe.

---

## 11. Worked examples

### 11.1 Set master volume to -20 dB (ROUTE.MASTER_VOLUME 0x0550)

Client sends a binary frame, request id 0x0007, handle 0:

```
01 00 07 00   type=CMD, flags, tag=7
00            handle 0
00            dir = SET
50            bRequest: command 0x50
00            reserved
00 00         wValue 0
02 05         wIndex 0x0502: page 0x05 (ROUTE), interface 2
04 00         wLength 4
00 00 A0 C1   -20.0f little-endian
```

Hub answers:

```
81 00 07 00   type=CMD response, tag=7
00 00         status OK, reserved
00 00         length 0
```

Every other session then receives a NOTIFY frame carrying the device's
`PARAM_CHANGED` packet for `master_volume.master_volume_db` with
`origin = 12` (the sender's session id), and the sender receives the same
frame and drops it because `origin` matches its own session.

### 11.2 Read the platform (SYS.PLATFORM 0x0120)

```
01 00 08 00  01 01 20 00  00 00 02 01  07 00     -> handle 1, GET, wIndex 0x0102, wLength 7
81 00 08 00  00 00 07 00  01 01 17 08 01 07 00  -> RP2350, fw 1.1.7, final (beta 0), 8 outputs
```

### 11.3 Subscribe to the peak meters at 10 Hz

`MEAS.LEVELS` is 0x0910: `req` 16 (0x10), `idx` 2306 (0x0902).

```json
{"t": "poll.subscribe", "id": 3, "handle": 0,
 "polls": [{"slot": 0, "req": 16, "val": 0, "idx": 2306, "len": 39, "hz": 10}]}
```

Then, ten times a second:

```
03 00 <seq16>  00 00 27 00  <39 bytes of MEAS.LEVELS>
```

---

## 12. Conformance checklist

A hub is conformant when it:

- [ ] advertises `_dspi._tcp` with the required TXT keys and answers `/dspi/v1/info`;
- [ ] negotiates sub-protocol `dspi-link-1` and sends `hello` first;
- [ ] defaults to `auth: none`, and when `pin` is on rate-limits failures and stores only hashes of tokens and of any fixed PIN;
- [ ] implements CMD with per-device ordering, `max_inflight`, and the status table;
- [ ] relays notifications verbatim with `origin` attribution and sends RESYNC on drop;
- [ ] probes every device with `SYS.PROTOCOL_INFO` first, reports `protocol`, and forwards nothing to a legacy device;
- [ ] tracks analyser watchers per session and swallows `MEAS.RTA_STOP` while another session is watching (section 7.15);
- [ ] implements poll subscriptions with fan-out and stops polling when unsubscribed;
- [ ] classifies every command it forwards by command ID and direction, and fails safe on unknown ones;
- [ ] classes a bulk SET with the device flag on as *config*, whole or in chunks (section 6.3);
- [ ] keeps handles stable, emits `device.added/removed/changed`;
- [ ] if it offers Wi-Fi or BLE links, adopts only devices whose token it provisioned over USB or that its user chose in open mode, never reveals the token, keeps one request in flight with same-seq resends, identifies itself with the same stable client ID and its own name on every link, keeps control with HELLO, releases it with BYE, reports `offline_reason` and `holder`, and never sets the take flag without a person's request (sections 9.1.2 and 9.1.3);
- [ ] lists a device it can reach over several links once, picks the link in the order USB, Wi-Fi, BLE, never fails over from USB, and moves between links in place only by taking control on the new link first (section 9.1.4);
- [ ] closes with the defined codes and survives client reconnect storms.

A client is conformant when it:

- [ ] discovers via DNS-SD and accepts manual entry;
- [ ] keys stored tokens and trust on `hid`, not on address;
- [ ] words its PIN prompt from `pin_source`;
- [ ] uses `caps` and `limits` instead of assuming hub kind;
- [ ] suppresses echoes by `origin`, never by `source` alone;
- [ ] re-reads state on any sequence gap or RESYNC;
- [ ] sends paged commands and polls only to a device with `protocol` major 1, with `wIndex` carrying the page and a non-zero `wLength` on every GET;
- [ ] retries only the codes section 8.1 names as retryable;
- [ ] for a device `offline` with `offline_reason` `in_use` or `taken`, shows the holder's name and uses the device through the hub that has it `online` when it can see one;
- [ ] takes the device lock before `STORE.SAVE_HOLD`, repeats the hold while it needs it, and ends it with 0 or 2 (section 7.16);
- [ ] gates device features on the wire version, page revisions and command reports, not on `fw` or `fw_beta` (section 10).

---

## 13. Change history

### 13.1 Changes from 1.2

Version 1.3 tracks DSPi firmware 1.1.7, whose vendor commands are addressed
by a page and a command number instead of one 8-bit opcode. The frame
layouts did not change: the page travels in the high byte of `wIndex`, which
CMD frames and polls already carried. Three changes are exceptions to the
additive rule of section 10, because the firmware's own change left no
additive choice. A 1.1 or 1.2 client connected to a 1.3 hub keeps working
with the hub itself, sees status `0x10` (or `0x86` for a legacy device) on
every device command it sends, because it sends page 0, and greys out
nothing.

- `hello.proto.minor` is 3. Version 1.2 is final.
- The policy table and every authorization decision are keyed by command ID
  and direction, not by `bRequest` (sections 6.3 and 9.3). The table is
  regenerated from the firmware registry, every GET is *read*, and
  write-as-read commands no longer exist. Exception to section 10: a hub
  with a 1.2 table classes paged commands by unrelated old opcodes.
- The auth `ok` carries `policy.denied_ids`, `[id, dir]` pairs, and sends
  `policy.denied` empty (section 7.3). Exception to section 10: a 1.2 client
  no longer learns what it is denied.
- Status codes 0x08..0x7F belong to the firmware and are forwarded verbatim;
  the table gains the firmware result codes 0x10..0x1A, and `0x02` and
  `0x03` now come only from legacy firmware or an unexplained USB STALL
  (section 8.1). A USB hub explains a STALL through `SYS.LAST_RESULT`
  (section 9.1). Exception to section 10: rule 5 reserved only 0x00..0x07.
- Section 8.1 says which codes a client retries.
- The device object gains `protocol` (section 7.4). A hub probes every device
  with `SYS.PROTOCOL_INFO` first and forwards nothing to a legacy device,
  answering `0x86 UNSUPPORTED`. A bridge does not attach one at all
  (section 9.2).
- `wIndex` is `(page << 8) | 2` (section 8.2). A GET carries a non-zero
  `wLength`.
- Device identity, names, snapshots, polls, locks, firmware install and
  analyser sharing name the 1.1.7 commands. The swallowed `MEAS.RTA_STOP` is
  answered `OK` with no payload (section 7.15).
- A bridge's non-bulk GET replies are up to 256 bytes, delivered whole, and
  USB-only commands through a bridge answer `0x16` (section 9.2).
- The worked examples use the 1.1.7 commands (section 11).
- The policy table follows the firmware's input blocks: `INPUT.SPDIF_RX_COUNT`
  (0x0326), `INPUT.SPDIF_RX_ENABLE` (0x0327) and `INPUT.I2S_RX_ENABLE`
  (0x0334) are *config* SETs and *read* GETs, and the per-input enable at
  0x0323 is gone. The bulk blob moves to wire V34 at the same 6136 bytes.
- The policy table follows firmware 1.1.7 at `827d07c`. The upmixer gains a
  second profile, so every upmixer parameter command is addressed by
  profile index (`FX.UPMIX_ROUTE` by profile and channel), and `FX.UPMIX_STATUS` (0x0881) grows from 16 to 32 bytes. The new
  upmixer commands (0x0882, 0x0883, 0x089E to 0x08A1) and the stereo
  spatializer (`FX.SPATIAL_*`, 0x08B0 to 0x08BA) are *control* SETs and
  *read* GETs. The new bench-only `DIAG.EQ_PROF*` and `DIAG.WIRECAP_*`
  commands are *config* SETs and *read* GETs. The bulk blob moves to wire
  V36 (V35 and V36 only append sections) and grows to 6284 bytes.
- The policy table follows firmware 1.1.7-beta2 at `ad11fef`, which adds
  AC-3 and DTS decoding on the S/PDIF input (RP2350; an RP2040 detects and
  mutes the streams). `INPUT.DECODE_CONFIG` (0x0360)
  is a *control* SET, a sound setting like the limiter, and its GET and
  `INPUT.SPDIF_RX_BITSTREAM_STATUS` (0x0328) are *read*. The bench-only
  `DIAG.AC3_BENCH_*` and `DIAG.DTS_PROF*` commands are *config* SETs and
  *read* GETs. The bulk blob moves to wire V37, which appends an 8-byte
  decode section and grows it to 6292 bytes. The new notification
  `NOTIFY_EVT_SPDIF_FORMAT` (0x0E) carries no source byte, so a hub relays
  it without an origin.
- The policy table follows firmware 1.1.7-beta3 at `de9684d` (`release/v1.1.7`,
  not yet tagged). The PDM sub output is gone, so `SYS.PDM_STATS` (0x0144)
  is retired and its row removed, and an RP2350 reports 8 outputs and an
  RP2040 4. The PWM output type's `OUTPUT.PIN_R` (0x0413) and
  `OUTPUT.PWM_LEVEL` (0x0415) are *config* SETs like `OUTPUT.PIN` and
  `OUTPUT.TYPE`, and `OUTPUT.PWM_PIN_AVAIL` (0x0414) is a *read*. The RADIO
  page (0x0D) is classed: every GET *read*, every SET *config* but
  `RADIO.BT_REMOTE` (0x0D56), a *control* transport press (section 9.1.2,
  decision 10). The bench-only `DIAG.DTS_PROF_IRQ` and radio, Bluetooth and
  USB bench `DIAG` commands (0xF070 to 0xF081) are *config* SETs and *read*
  GETs. The bulk blob moves to wire V38, which drops the sub output from
  every channel, output and pin array and shrinks it to 5920 bytes. This is
  not an append: `master_volume_db` moves from offset 4700 to 4404, and the
  firmware refuses a V37 SET. The new radio-build notifications
  `NOTIFY_EVT_RADIO` (0x12), `NOTIFY_EVT_BT_STATE` (0x13) and
  `NOTIFY_EVT_BT_NOW_PLAYING` (0x14) carry no source byte, so a hub relays
  them without an origin. Firmware flag `WIRED_ONLY` marks the SETs refused
  over Wi-Fi (section 9.1.2), and the telemetry push datagram is described
  there.
- The registry copy follows firmware `908d029` (tag `v1.1.7-beta3`). No
  command, size or policy class changes. `WIRED_ONLY` now stays on bootloader
  entry alone, and factory reset no longer turns off wireless control,
  AirPlay or Bluetooth audio (section 9.1.2).
- A Console hub may reach a DSPi with a radio (Pico W, Pico 2 W) over the
  firmware's UDP control service, a third device link (section 9.1.2). The
  device object's `link` gains the value `wifi`. Provisioning the token,
  open mode, identity by serial, one object for a device on both links,
  resends and liveness are hub behaviour only. A bridge does not offer the
  link (section 9.2). Additive under section 10.
- The device takes UDP control from one network controller at a time. A
  hub with a `wifi` link is that controller: it identifies itself by a
  client ID taken from `hid` and by its own name, keeps control with HELLO,
  releases it with BYE, and never takes control back by itself (section
  9.1.2). The device object gains `offline_reason` and `holder`, so a client
  can show who holds a device (section 7.4). Additive under section 10.
- Status codes 0x08 `AUTH`, 0x09 `DISABLED` and 0x0A `IN_USE` are the
  firmware's Wi-Fi access statuses, which a hub consumes and never forwards
  (section 8.1). `0x16` also covers wired-only commands over Wi-Fi.
- Notifications with source `UDP` (10) are attributed only by a hub whose
  link is `wifi` (sections 7.15 and 8.3).
- `fw.install` for a `wifi` device answers `unsupported` (section 7.8).
- A device's own `_dspi._udp` service is not a hub (section 3.4).
- A Console hub may also reach a DSPi with a radio over Bluetooth LE, from
  firmware `a379cce`, `e88a93d` and `fc34093` (section 9.1.3). The device
  object's `link` gains the value `ble`. BLE carries the same messages as
  the Wi-Fi link, Wi-Fi and BLE share one holder of control, writes over BLE
  carry source `BLE` (11), which only a hub whose link is `ble` attributes
  (sections 7.15 and 8.3), and `fw.install` for a `ble` device answers
  `unsupported`. A host without Bluetooth never offers the link. Additive
  under section 10.
- A hub picks one link per device, in the order USB, Wi-Fi, BLE, and clients
  do not choose. Losing USB takes the device offline: a hub no longer fails
  over in place from USB to Wi-Fi. It may move a device in place between
  Wi-Fi and BLE, and up to USB, taking control on the new link first
  (section 9.1.4, which replaces "One device, two links" in section 9.1.2).
- Corrections to section 9.1.2: open mode is on by default, the telemetry
  push also works over BLE (250 ms floor), and DISCOVER byte 7 bit 0 is
  clear while open mode is live. DISCOVER byte 64 gains bit 2, the holder is
  on BLE.
- The policy table and the registry copy follow firmware `fc34093`.
  `RADIO.BLE_STATUS` (0x0D48), `RADIO.BT_AAC_STATUS` (0x0D58) and
  `SYS.LED` (0x0125) GETs are *read*. The `SYS.LED` SET, a device-wide
  setting, and the USB-only `RADIO.BT_AAC_CONFIG` (0x0D59) SET are *config*,
  as are the SETs of the bench-only `DIAG.AAC_BENCH*` (0xF066 to 0xF068)
  and `DIAG.BT_AAC_INJECT` (0xF083), whose GETs
  are *read*. `RADIO.CTRL_CONFIG` gains the BLE enable bit 0x02, and its SET
  stays USB only.
- The policy table and the registry copy follow firmware `871ca71`. Control
  Surface records name their channels with a 16-bit mask, so target groups
  and the command that wrote them are gone. Each record with a new layout
  has a new number, so an older host is refused instead of misreading it:
  `CS.BINDING` (0x0A23), `CS.IR_CMD` (0x0A34), `CS.MACRO` (0x0A53),
  `CS.MACRO_STEP` (0x0A54) and `CS.DISPLAY_PAGE` (0x0A74, now 24 bytes with
  a label). Their classes are unchanged. A hub with an older table treats
  the new numbers as unlisted, so it refuses even their GETs to anyone but
  an admin.
- In the same update `RADIO.WL_SOURCES` (0x0D49) replaces the separate
  Bluetooth and AirPlay config commands. Its SET is *config*, as are those
  of `RADIO.VBAN_NAME` (0x0D4B), `RADIO.BT_APTX_CONFIG` (0x0D5A) and the
  bench-only `DIAG` commands added at 0xF069 to 0xF08A. The
  `RADIO.VBAN_STATUS` (0x0D4A) SET, which only clears counters, and the
  `DYN.LOUDNESS_TREBLE` (0x0734) SET are *control*. `INPUT.SOURCES` (0x0313)
  and `RADIO.BT_APTX_STATUS` (0x0D5B) are *read*, and `RADIO.WIFI_COUNTRY`
  (0x0D22) loses its SET. The bulk blob stays at wire V38. The notifications
  `NOTIFY_EVT_BT_AAC` (0x15) and `NOTIFY_EVT_INPUT_SOURCES` (0x16) carry no
  source byte, so a hub relays them without an origin.
- Firmware built with AirPlay stops BLE control while a Wi-Fi audio stream
  plays and Wi-Fi control is on, from firmware `7923963` (section 9.1.3).
- The policy table and the registry copy follow firmware `61fb265`
  (`release/v1.1.7`, on the way to beta 4, not yet tagged). Device settings
  now save themselves, which the new section 7.16 describes.
  - Removed: `STORE.OUTPUT_CONFIG_MODE`, `STORE.OUTPUT_CONFIG_SAVE`,
    `STORE.FACTORY_RESET`, `ROUTE.MASTER_VOLUME_MODE`,
    `ROUTE.MASTER_VOLUME_SAVE`, `ROUTE.MASTER_VOLUME_SAVED`, `CS.SAVE` and
    `CS.REVERT`. Four of their numbers have new meanings: 0x0220
    `STORE.SAVE_POLICY`, 0x0221 `STORE.SAVE_STATE`, 0x0230
    `STORE.RESET_SOUND` and 0x0551 `ROUTE.STARTUP_VOLUME`.
  - New *config* SETs: `STORE.PRESET_RECALL` (0x0218), `STORE.SAVE_POLICY`
    (0x0220), `STORE.SAVE_NOW` (0x0222), `STORE.SAVE_HOLD` (0x0223),
    `STORE.TEMPORARY` (0x0224), `STORE.ERASE` (0x0231), `OUTPUT.SLOT_COUNT`
    (0x0416), `OUTPUT.ENABLE` (0x0417), `ROUTE.STARTUP_VOLUME` (0x0551) and
    `CS.AUTO_TRIGGER` (0x0A5A).
  - New *control* SETs: `STORE.PRESET_UNDO` (0x0217), `STORE.RESET_SOUND`
    (0x0230), the tone controls `DYN.TONE_*` (0x0740 to 0x0745),
    `CS.AUTO_ARM` (0x0A5C) and the channel links `LINK.*` (page 0x0E). Every
    GET is *read*.
  - The bulk blob moves to wire V42. V41 laid it out again at 5692 bytes, so
    `master_volume_db` is at offset 5524 and the header gains a flags word at
    offset 12.
- A bulk SET whose device flag is on is *config* (section 6.3). It is the one
  bit of a command payload a hub reads. It replaces the output-config "with
  preset" setting, which the firmware no longer has.
- Source value `AUTOMATION` (12) and the events 0x17 and 0x18 are relayed with
  `origin` 0 (section 8.3).
- The device fixtures are a new capture at wire V42 (section 9.3).

### 13.2 Changes from 1.1

Version 1.2 adds hub administration for hubs without a screen, and makes
authentication opt-in. Every change is additive under section 10, so 1.1
hubs and clients keep working: a 1.1 client pairs with a fixed PIN exactly as
with a window PIN, and only its prompt wording may read oddly.

- `hello.proto.minor` is 2.
- Hubs default to `auth: none` and offer `pin` during setup, with the control
  starting off (section 6.1). The conformance checklist changes to match.
- A hub in `pin` mode may use a fixed PIN chosen by the user instead of
  window PINs (section 6.2). `hello` gains `pin_source` (section 7.2). A
  fixed PIN is never invalidated by failures, gains a hub-wide rate limit,
  is stored as a salted slow hash, and revokes every token when changed.
- New capabilities and messages for administering a hub: `hub_config`
  (`hub.config.get`, `hub.config.set`, `hub.config.changed`), `wifi`
  (`hub.wifi.scan`, `hub.wifi.join`), `auth_config` (`hub.auth.set`),
  `reset` (`hub.restart`, `hub.reset`) and `hub_update` (`hub.update`,
  `hub.update.done`), in sections 7.10 to 7.14. FWDATA frames also carry
  hub firmware (section 8.5).
- A hub may serve paths of its own outside `/dspi/` that carry no device
  commands (section 4.2).
- A hub may keep its snapshot cache fresh by re-reading the bulk blob after a
  change instead of patching it (section 7.5).
- Section 7.3 now points to section 8.3 for `origin`; it named 9.2 by
  mistake.
- Section 9.2 recommends 1 Mbaud, notes that a bridge cannot enable its own
  UART link, and points to the new `esp32_bridge_spec.md`.
- Device names can live on the board (section 7.4). `name` prefers the
  board's own name, `device.rename` writes it to name-capable firmware, and
  `NOTIFY_EVT_DEVICE_NAME` (0x10) keeps every hub's inventory current. A
  hub's stored name is copied onto an unnamed board once. `device.rename` for
  an unknown handle answers `no_device`. Hub behaviour only; no message
  changes.
- The policy table classes `REQ_SET_DEVICE_NAME` (0x56) as *control*, like
  `device.rename`, and `REQ_GET_DEVICE_NAME` (0x57) as *read*. It renames
  0x54/0x55 to the input source name commands, also *control* / *read*, and
  drops the retired channel gain and mute rows they replace.
- Section 7.15 adds analyser sharing: a hub tracks which sessions are
  watching the analyser, swallows `RTA_CTL_STOP` while another session is,
  and attributes `NOTIFY_EVT_RTA_CONFIG` (0x0D, source byte at offset 16)
  like `PARAM_CHANGED`. Hub behaviour only; no message changes.
- The policy table gains `REQ_OUTPUT_LATENCY` (0x03), added to the firmware
  after beta5: *config* to set, *read* to get (section 6.3). Additive under
  section 10; a hub with an older table treats it as *config* both ways.
- Section 7.7 lists the DSPi Console flows that take the device lock
  (configuration import, preset save and copy, output configuration and
  flash saves, IR learn, firmware install). Client behaviour only; no
  message changes.

### 13.3 Changes from 1.0

Version 1.1 tracks firmware v1.1.6-beta5 (wire format V32). Every change is
additive under section 10, so 1.0 hubs and clients keep working. The one
exception is the `fw.install` `version` string, which a client keeps
suffix-free for a minor-0 hub (section 7.8).

- `hello.proto.minor` is 1.
- The device object gains `fw_beta` (section 7.4), read from byte 6 of the
  now 7-byte `REQ_GET_PLATFORM` reply. `fw.install` and `fw.done` carry the
  beta number too (section 7.8).
- The policy table may class each direction of one `bRequest` separately
  (sections 6.3 and 9.3). It gains `REQ_SET_TUBE_PARAM` (0x3E),
  `REQ_GET_TUBE_PARAM` (0x3F), `REQ_LIMITER` (0x81) and
  `REQ_GET_CLOCK_DIAG` (0x82).
- Examples and sizes move from wire V30 (5980-byte bulk blob) to V32 (6136
  bytes), and the device fixtures are recaptured from beta5 firmware.
- The `REQ_RTA_GET_BANDS` (0x0B) poll length in the section 7.6 example and
  in `fixtures/messages/poll_subscribe.json` is 82 bytes, the firmware's
  `RtaBandFrame` size, not 80. The status poll example and the
  `poll_status.bin` fixture carry the 41-byte 17-channel frame.
- `REQ_RTA_GET_BANDS_ALL` (0x0F) is marked USB-only in the policy table: a
  bridge hub returns `0x02 ERROR` for it, and clients poll 0x0B per channel
  (section 9.2). Section 9.2 also records the bridge's 132-byte `GET`
  response and 64-byte `SET` payload caps.
- Section 6.3 now documents that `REQ_SET_ALL_PARAMS` (0xA1) and
  `REQ_PRESET_LOAD` (0x91), both still *control*, apply output and interface
  pin configuration when the device is in the "with preset" output-config
  mode (0x98). The policy rows carry matching notes.
