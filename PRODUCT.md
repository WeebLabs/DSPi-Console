# Product
<!-- impeccable:product-schema 1 -->

> NEEDS OWNER REVIEW. Captured on 2026-12-06 from README.md and the existing app only, with no interview. Every line below is inferred from those sources; correct anything that is wrong before relying on it.

## Platform
macOS (native SwiftUI and AppKit app). Not one of the skill's platform values; treat it as native desktop, not web.

## Users
People who build and tune a DSPi audio processor (a Raspberry Pi Pico or Pico 2 running the DSPi firmware): setting up speakers, crossovers, room and headphone EQ, routing and control hardware. They sit at a Mac with the board connected over USB, often listening while they adjust.

## Product Purpose
Console is the macOS app for setting up and controlling a DSPi. It draws and edits EQ on a response graph, routes inputs to outputs, aligns speakers in time, runs effects, wires up knobs and remotes, stores presets on the device, and installs matching firmware. Success is a device that sounds right and keeps its settings.

## Positioning
The app and the firmware ship as a matched pair with the same version number, and the app gates features on what the connected device reports. It is the reference client for the firmware's vendor protocol and doubles as a DSPi Link hub that shares devices with phones, browsers and other Consoles on the local network.

## Operating Context
- One main window (channel list sidebar, response graph, dashboard) plus tool windows and a Settings window with a grouped sidebar (Application, Display, System, Control).
- A status row shows the connection dot, the device picker and short-lived notices (lock and refused-write messages).
- Devices are reached over USB directly, or through a DSPi Link hub (another Console or an ESP32 bridge). Wi-Fi control of boards with a radio is being added.
- Settings pages appear only when the connected device supports them. Writes to flash go through an explicit save bar.

## Capabilities and Constraints
- Firmware install is USB only.
- Dark mode only. Light mode is not rendered or tuned.
- UI copy never uses em-dashes. Stacked rows keep their columns aligned.
- Secrets (Link pairing tokens, the Wi-Fi control token) live in the Keychain and are never shown.

## Brand Commitments
Name "DSPi Console", publisher Weeb Labs. Plain, specific wording in UI and docs (see README.md for the voice).

## Evidence on Hand
README.md (user guide with screenshots under Images/). No testimonials, metrics or customer claims exist; do not invent any.

## Product Principles
- The device is the source of truth: show what it really holds and re-read after a refusal.
- Never hide which path reaches the device, and never let an unavailable action fail after the fact when it can be disabled up front.
- Match the firmware exactly. No feature the connected build cannot do.
