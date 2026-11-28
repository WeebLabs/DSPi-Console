# DSPi Link Protocol Specification

*Version: 1.3 (draft)*
*Status: draft. Version 1.3 tracks DSPi firmware 1.1.7, whose vendor commands are paged. dspi-link-js and the ESP32 bridge (`spec/esp32_bridge_spec.md`) implement 1.3; the DSPi Console `feature/dspi-link` branch implements 1.1*
*Last updated: 2026-11-28 (the change history is in section 13)*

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
   USB, UART and I2C with full parity. Link carries that same shape byte for
   byte. When the firmware adds a command, every hub and client can use it
   with no change to this protocol. The hub never interprets command payloads.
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
| Hub | The process that owns the physical link to one or more DSPi devices and serves them over the network. Kinds: `console` (Console in gateway mode, USB) and `bridge` (standalone microcontroller, UART). |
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
| `admin` | Everything, including *config* (pins, input sources, control interfaces, control surfaces, flash writes of device-level config, factory reset, bootloader entry, firmware install, hub settings, client management). |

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
*config* by that fact alone, and preset save, load, delete and naming, the
device and input source names, the input source and the bulk SET are
*control*.

Two *control* commands can reach hardware configuration under one device
setting. When the device's output-config persistence mode is "with preset"
(set by `STORE.OUTPUT_CONFIG_MODE` 0x0220, which is *config*), the firmware
applies the output pins, output types, I2S BCK/MCK pins, S/PDIF RX pin and
ADAT configuration carried in a bulk blob (`STORE.ALL_PARAMS` SET, 0x0240) or
a preset slot (`STORE.PRESET_LOAD` 0x0211), so a `control` session can change
the wiring through those two commands. In the default "independent" mode they
change live parameters only. This is an accepted trade-off: the two commands
stay *control* because they are the normal way a control user restores a
configuration, and an admin who wants control users kept away from the
wiring leaves the device in independent mode.

A command with both directions has one class per direction, and the two
usually differ: `DYN.LIMITER_THRESHOLD` (0x0711) is *control* to set and
*read* to get, and `OUTPUT.LATENCY` (0x0420), a device-global flash write
followed by a muted output restart, is *config* to set. Section 9.3 gives the
table encoding.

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
 "policy": {"denied": [], "denied_ids": [[304,0],[560,0]]}}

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
(0x0130) and `STORE.FACTORY_RESET` (0x0230), both SETs. `policy.denied` is
the 1.2 field, which held `[bRequest, dir]` pairs; a 1.3 hub always sends it
empty, because a `bRequest` cannot name a paged command, so a 1.2 client
greys out nothing and the hub still enforces the role. Added in 1.3.

### 7.4 Device inventory

```json
{"t": "device.list", "id": 5}
{"t": "ok", "id": 5, "devices": [
  {"handle": 0, "serial": "E46058388B1A2E2C", "name": "Living room",
   "platform": 1, "fw": "1.1.7", "fw_beta": 0, "outputs": 9, "inputs": 8,
   "protocol": {"major": 1, "minor": 0},
   "wire_version": 32, "state": "online", "link": "usb",
   "locked_by": null}
]}
```

| Field | Source |
|-------|--------|
| `handle` | Hub-assigned, section 2. Stable until `device.removed`. |
| `serial` | `SYS.SERIAL` (0x0121). |
| `name` | The board's own name (`SYS.DEVICE_NAME` 0x0124) when it is set. Otherwise the hub-stored name, and failing that a default derived from the serial. The hub applies this order each time the device comes online. |
| `platform`, `fw`, `outputs` | `SYS.PLATFORM` (0x0120), 7-byte read with the same layout as the 1.1.6 `REQ_GET_PLATFORM` reply. `fw` is `major.minor.patch` from bytes 1, 4 and 5, or from the byte 2 nibbles on legacy firmware that returns only 4 bytes. |
| `fw_beta` | Byte 6 of the same read: the beta number, 0 for a final release. Betas of one patch share its `fw` string, so this is the only field that tells them apart. A hub omits it when the device returns fewer than 7 bytes, and a client treats a missing field as unknown, not as 0. Added in 1.1. |
| `protocol` | The device's vendor protocol version, `major` and `minor` from bytes 4 and 5 of `SYS.PROTOCOL_INFO` (0x0110). Absent for a legacy device. Added in 1.3. |
| `inputs` | Compile-time input count if the hub knows it; else omitted. A client that needs the channel layout and finds `inputs` missing reads it from the bulk header (`STORE.ALL_PARAMS`). |
| `wire_version` | From the bulk header, if the hub has read it; else omitted. Clients must still read it themselves. |
| `state` | `online`, `offline` (known device currently unplugged; handle retained for 60 s), `updating` (firmware install in progress). |
| `link` | `usb` or `uart`. Tells a client what to expect for latency and bulk timing. |
| `locked_by` | Session id holding an exclusive lock, or `null`. |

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
travel with it, so it keeps its name on any hub or computer. A board rename
restarts the board's outputs briefly.

A hub that holds a stored name for a board reporting an empty
name writes the stored name to the board once at attach. It deletes its
stored entry when the board accepts that write, when it reads a non-empty
board name, and on any `NOTIFY_EVT_DEVICE_NAME` for that board, so a later
clear is never undone. The full rules are in the firmware repo's
`Documentation/Features/device_name_spec.md`.

### 7.5 Snapshot

```json
{"t": "device.snapshot", "id": 6, "handle": 0}
{"t": "ok", "id": 6, "handle": 0, "wire_version": 32, "age_ms": 120,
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
  {"slot": 0, "req": 16,  "val": 0, "idx": 2306, "len": 41, "hz": 10},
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
41 on a 17-channel RP2350 and 21 on a 7-channel RP2040, so a client reads the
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
| Output configuration save (`STORE.OUTPUT_CONFIG_SAVE`) | `Saving output configuration` | 5000 |
| Flash save (a `STORE.PRESET_SAVE` to the active slot; firmware 1.1.7 has no separate flash save) | `Saving to flash` | 5000 |
| IR learn, from arm until the result, cancel or timeout | `Learning an IR code` | 15000 |
| Firmware install, from before `SYS.ENTER_BOOTLOADER` until the install ends | `Installing firmware` | 60000 |

If the lock is refused the flow sends nothing and says "Another console is
applying changes". The same wording appears briefly in the status row when an
ordinary command is answered `0x85 LOCKED`. The Console's configuration
import applies its document as individual commands, not the `STORE.ALL_PARAMS` SET.
A firmware install's lock normally ends with the device: the reboot detaches
it from the hub.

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
copies the UF2 and
waits for the device to re-enumerate with the expected version. The device is
`updating` throughout and `device.changed` fires at each state.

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
at offset 16, is `HOST_SET`, `BULK_SET` or (over a bridge) `UART`, and the hub
attributes it to the session whose `MEAS.RTA_CONFIG` SET it answers, exactly as
it attributes `PARAM_CHANGED` (section 8.3). That attribution is how a client
tells its own echo from another session's change. A hub relays the packet
verbatim like every other notification.

**Viewers.** The `MEAS.RTA_CONFIG` SET, `MEAS.RTA_START`, `MEAS.RTA_STOP` and
`MEAS.RTA_RESET` are classed *control*, so a viewer can watch whatever configuration the device holds (band
reads auto-start the analyser) but cannot choose channels. Letting viewers
take part is a possible later relaxation and would need the same per-session
rules above.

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

Byte 0 of a CMD response. Codes 0x00..0x7F are the firmware's: 0x00..0x07
are its UART transport statuses and 0x10..0x1A its command result codes
(`VC_*`, firmware `commands.md`). A bridge forwards the UART status untouched
and a Console hub maps its USB result onto the same table (section 9.1).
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
| 0x07 | FRAME_ERROR | Malformed frame between bridge and device. |
| 0x10 | VC_ERR_UNKNOWN | No such command on this device's build (for example an RP2350-only command on an RP2040). |
| 0x11 | VC_ERR_DIRECTION | The command has no GET, or no SET. |
| 0x12 | VC_ERR_LENGTH | Wrong SET payload length. |
| 0x13 | VC_ERR_ADDRESS | `wValue` out of range, or non-zero for a command that addresses nothing. |
| 0x14 | VC_ERR_VALUE | A payload value out of range, or a NaN or infinite float. |
| 0x15 | VC_ERR_UNSUPPORTED | A valid value this device cannot do. |
| 0x16 | VC_ERR_BLOCKED | Not allowed on the device's transport to the hub (a USB-only command through a bridge). |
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
  sent them. Commands for different devices may interleave. A client may keep
  up to `max_inflight` requests outstanding per device; the hub answers
  `RATE_LIMITED` beyond that.
- **GET length.** A client sends the `wLength` it wants, never 0: over USB a
  read of 0 bytes returns nothing, while over UART it returns the whole
  reply, so its meaning depends on the hub. A GET response may be shorter
  than `wLength` (the firmware clamps). Clients size by `length`.
- **Bulk.** `STORE.ALL_PARAMS` (0x0240) goes through unchanged in both
  directions: a GET with `wLength` up to `max_payload`, and a SET of exactly
  the blob size (6136 bytes for wire formats 32 and 34, 6252 for 35, 6284 for 36). Clients never use the
  chunked form `STORE.ALL_PARAMS_CHUNK` (0x0241) over Link; how the hub moves
  the blob to the device is its own business (single-shot on macOS, chunked
  on a Windows hub, one UART frame on a bridge).
- **Timeouts.** The hub waits long enough for its link to the device, then
  answers `TIMEOUT`. Over USB that is at least 2 s for a response and 5 s
  for bulk. A hub whose link has known, bounded timing may wait less, and
  its own specification gives the figures; a bridge on a 1 Mbaud UART waits
  about 160 ms, 280 ms for bulk (`esp32_bridge_spec.md` section 7.2).
  Flash-writing commands can blind the device for about 45 ms; hubs must
  not treat one timeout as a device loss.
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
(USB EP 0x83, or UART type 0x40 frames) to every authenticated session.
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
dropped notifications for this session (slow reader), 1 = device reattached,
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

### 9.1.1 Windows Console hub

DSPi Console for Windows implements the same hub with these differences,
none of which are visible to clients:

- **Bulk transfers.** WinUSB caps a control transfer's data stage at 4096
  bytes, so a Windows hub cannot issue `STORE.ALL_PARAMS` for the 6284-byte
  blob (wire V36; the size grows with the wire format).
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
  unchanged on any USB hub kind.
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

### 9.2 Bridge hub (UART)

- Requires the device's UART control interface enabled over USB once, with
  `notify_enable = 1` and a baud of 1000000 (recommended) or 921600 (the
  6284-byte V36 bulk read takes about 63 ms at 1 Mbaud, 545 ms at 115200).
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
  bridge poll `MEAS.RTA_BANDS` (0x0923) per channel instead, the chunked
  bulk commands, and the SETs of the transport configuration. Non-bulk `GET`
  replies are up to 256 bytes and arrive whole (`SYS.PROTOCOL_INFO` reports
  the device's limits). A bridge caps every `SET` payload at 64 bytes, except
  the `STORE.ALL_PARAMS` SET, so a longer `SET` answers `OVERSIZE`.
- Relays type 0x40 UART notification frames as NOTIFY. Because a busy request
  stream starves UART notifications, the bridge must leave idle gaps: a
  minimum of 2 ms between the end of one response and the start of the next
  request is enough for the firmware to emit queued notifications.
- Advertises a `poll_budget_bps` that fits the baud rate after leaving half
  the bandwidth for commands and notifications (about 40000 bps at 1 Mbaud).
- Omits `fw_install`. Firmware updates for a bridged device need physical USB
  access until the firmware gains a UART-side update path.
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
| `fixtures/device/bulk_v32.bin`, `status_wvalue9.bin`, `platform.bin` | Real device captures with the decoded values in the `capture.json` sidecar. `status_wvalue9.bin` is the `MEAS.LEVELS` reply, whose bytes are unchanged from the 1.1.6 status frame it was captured as. | Decoder tests, so Swift, C#, TypeScript and Kotlin all decode the same bytes to the same numbers. |
| `conformance/` (planned, not yet in the repository) | A reference client that drives any hub through the checklist in section 12, and a reference hub (Python, on the existing `tools/dspi_test` USB layer) that any client can be tested against. | CI for every implementation. |

An implementation embeds `policy/commands.json` as a resource and records the
spec version it was taken from. A hub must treat a command ID, or a
direction of one, absent from its embedded table as `config`.

Each row is an object such as
`{"id": 1360, "name": "ROUTE.MASTER_VOLUME", "classes": {"get": "read", "set": "control"}}`
with an optional `note`. `classes` has one entry per direction the command
has. The table is reviewed by hand: a new firmware command is added with the
class of the 1.1.6 command it replaces, if any, and otherwise by judgement.
The 1.2 table, keyed by `code` (the 1.1.6 opcode), is retired.

## 10. Versioning and compatibility rules

1. The URL path carries the major version (`/dspi/v1`). A hub may serve
   several majors on different paths during a transition.
2. `hello.proto.minor` is additive. A client uses only what the hub's `caps`
   and minor version say exist.
3. JSON: unknown fields ignored by both sides; unknown request types get
   `unknown_type`; unknown events are dropped.
4. Binary: `flags` bits and reserved bytes are 0 when sent and ignored when
   received; unknown frame types are dropped or answered `UNSUPPORTED`.
5. Status codes 0x00..0x7F are the firmware's and are forwarded verbatim;
   Link codes live at 0x80 and above.
6. Firmware compatibility is otherwise not Link's concern. A client gates
   features on the device's own reports (`SYS.PAGE_LIST`,
   `SYS.PAGE_COMMANDS`, `SYS.COMMAND_INFO`, `SYS.PLATFORM` and the bulk
   wire-format version) exactly as it does over USB. The hub passes commands
   through even when it does not know them. The one exception is the firmware
   generation: a hub reports it in the device object and forwards nothing to
   a legacy device (section 7.4).
7. The hub's authorization table is the one place where a new firmware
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
81 00 08 00  00 00 07 00  01 01 17 09 01 07 00  -> RP2350, fw 1.1.7, final (beta 0), 9 outputs
```

### 11.3 Subscribe to the peak meters at 10 Hz

`MEAS.LEVELS` is 0x0910: `req` 16 (0x10), `idx` 2306 (0x0902).

```json
{"t": "poll.subscribe", "id": 3, "handle": 0,
 "polls": [{"slot": 0, "req": 16, "val": 0, "idx": 2306, "len": 41, "hz": 10}]}
```

Then, ten times a second:

```
03 00 <seq16>  00 00 29 00  <41 bytes of MEAS.LEVELS>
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
- [ ] keeps handles stable, emits `device.added/removed/changed`;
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
- [ ] gates device features on the device's own version and capability reports.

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
