# Vendor protocol registry

These files are copied verbatim from the firmware repository
(`WeebLabs/DSPi`, `Documentation/protocol/`). They are the source of truth
for every vendor command the Console sends.

- `dspi_commands.json` lists every page and command of the paged protocol.
  `Tools/VendorProtocol/gen-vendor-commands.swift` turns it into
  `DSPi Console/VendorCommands.swift`.
- `legacy_map.json` maps each 1.1.6 opcode to its 1.1.7 command, and carries
  the result-code to `PIN_CONFIG_*` status mapping.

Copied from the firmware working tree (uncommitted, on top of commit `ba90e06`), for `RADIO.WIFI_COUNTRY` becoming read only (RADIO page revision 3) and the removal of the reserved rows SYS 0x44, RADIO 0x43 and RADIO 0x55. `INPUT.SOURCES` sends a change event, `NOTIFY_EVT_INPUT_SOURCES` 0x16, that is not in this registry; Console defines it in `Constants.swift` from the firmware's `notify.h`. A release must
replace both files with the copies from the firmware tag whose UF2 images it
bundles, then regenerate:

```
swift Tools/VendorProtocol/gen-vendor-commands.swift
```

Never edit these files or the generated Swift by hand. `VendorCommandsTests`
fails when the generated file and the registry disagree.
